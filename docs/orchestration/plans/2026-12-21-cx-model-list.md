# cx Model List: Terminal Matches the Editor, Copilot's Own List, Vertex Fixes Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use orchestration:sdd (recommended), orchestration:sdd-slim (mechanical low-risk work), or orchestration:exec-plan (separate session) to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** The terminal `/model` list shows the same models as the editor's picker. Both lists use the models Copilot says the account can use. `vertex` works as another name for `google-cloud`.

**Architecture:**
1. ACP's catalog moves into the runtime (`src/runtime/model_list.zig`) and both front ends use it. The terminal UI computes it once on the background load task.
2. A capped, fuzzed parser (`src/gateway/copilot_models.zig`) reads Copilot's `/models` reply.
3. A background fetch owned by the runtime (`src/runtime/copilot_list.zig`) sends one request per runtime. Its deadline is polled and its shutdown is bounded.
4. A pure merge puts the fetched list into the catalog. The UI applies it from a small poller in `src/ui/copilot_list_ui.zig`.
5. Vertex: a hint in one error message, plus `gateway.models.canonicalRef`, which runs at the six places a model ref enters cx.

**Tech Stack:** Zig 0.17.1 std only, go-task v3, the repository's `TestUi`, the e2e and ACP harnesses, the fake provider, and `shared.net.Loopback` as the fake HTTP server.

**Spec:** `docs/orchestration/specs/2026-12-21-cx-model-list-design.md` (R1–R14).

**Base:** branch `model-list` from `main` at the commit that adds this plan. Before Task 1, run `task ci` in the working tree (expected: exit 0).

## Global Constraints

- Zig `0.17.1` only; no dependencies (`build.zig.zon` `.dependencies = .{}`).
- No source file over 1,500 lines (`scripts/check-file-size.sh`). Files near the cap that this plan touches:
  - `src/ui/app.zig` 1,324;
  - `src/config/load.zig` 1,217;
  - `src/ui/run.zig` 1,142;
  - `tests/e2e/ui.zig` 1,092;
  - `src/acp/dispatch.zig` 1,052.

  New code goes into new files where these would grow past about 1,400.
- Cross-module imports target only front doors (`scripts/check-boundaries.sh`): `src/ui` and `src/acp` reach the new runtime code through `src/runtime/runtime.zig`, and the parser is reached through `src/gateway/gateway.zig`.
- No network or blocking disk I/O before first paint. Credential checks run only on the load task, ACP handlers or the Copilot task, never on the UI loop or under ACP's server mutex.
- Outbound connections only to configured providers. The model-list request goes only to the Copilot base URL cx already uses, only when Copilot has a credential, and only after the first paint.
- All HTTP goes through `src/shared/net.zig`.
- Pass allocators explicitly; the list lives in the caller's arena. Every list and buffer has a hard cap: reply ≤ 1 MiB, ≤ 512 models, id 1–128 bytes.
- Secrets never reach logs, sessions or error messages. A failure names only the HTTP status or the error name, never the body or the token. Request headers are built in a `secret.Wiping` arena that is wiped after the request.
- Every parser of outside bytes has a fuzz target registered in `tests/fuzz/targets.json` (`copilot_models`).
- A `std.Io` `error.Canceled` is never swallowed: it propagates, or is mapped to a cancelled status after `io.recancel()`. No `else` prong on an exhaustive switch over an error set.
- Tests never touch the real Keychain, `~/.cx`, real providers or the network. They use the fake provider, a temp `CX_HOME`, `CX_NO_KEYCHAIN=1`, test env credentials (e.g. `ANTHROPIC_API_KEY`), and `shared.net.Loopback` as the Copilot stand-in through `provider.copilot.baseURL` in `CX_CONFIG_CONTENT`.
- `task ci` exits 0 before every commit.

These conventions bind every task too:

- Every commit message ends with the line `Claude-Session: https://claude.ai/code/session_013kg9L3isTJdk8x68gw6yuv`, in the repo's style, e.g. `feat(ui): … (ML R4)`.
- Every test this plan adds has `ML R<n>` in its name.
- `task ci` takes 10–20 minutes; run it as `timeout 2400 task ci`. Never run `task smoke`.
- Unit tests: `zig build test -Dtest-filter="<text>" --summary failures`. e2e: `zig build e2e -Dtest-filter="<text>"`.
- The e2e log always prints "the session log has 1 times, not 2" / "want 2 times: Finished." and a "failed command" line. These come from intentional negative self-tests in `tests/e2e/term.zig`: they are noise.
- `dupeZ` does not exist in Zig 0.17.1; use `dupeSentinel(u8, x, 0)`.
- After each code step, run `wc -l` on grown files; none may pass 1,500.

## Spec Coverage

| Requirement | Task(s) |
|---|---|
| R1: one runtime model-list function | Task 1 |
| R2: ACP list unchanged while no Copilot list | Task 1 |
| R3: terminal UI computes the list once on the load task | Task 2 |
| R4: `/model` picker order and details | Task 2 |
| R5: `/model` during loading still says `cx is still loading` | Task 2 |
| R6: empty list → no picker, exact message | Task 2 |
| R7: docs | Task 2 (list), Task 7 (Copilot, smoke) |
| R8: one Copilot `/models` request per runtime, credential check in the task | Task 5 |
| R9: total capped parser, fuzz target `copilot_models` | Task 4 |
| R10: fetched Copilot rows replace built-ins; live picker refresh | Task 6 |
| R11: failure keeps built-ins, one dim note | Task 5 (reasons), Task 6 (note) |
| R12: bounded shutdown, leak flag, `deinit` waits | Task 5 |
| R13: `google` API-key error hint | Task 3 |
| R14: `vertex` = `google-cloud` at every entry point; auth; config warning | Task 3 |

Task order: 1 → 2 → 3 → 4 → 5 → 6 → 7. Task 3 depends only on `main`. Tasks 4–7 build on Tasks 1–2.

---
### Task 1: One model list in the runtime; ACP forwards to it

**Implements:** R1, R2

**Files:**
- Create: `src/runtime/model_list.zig` — `pub fn catalog`, `pub fn withCurrent`, `fn appendNew` (moved from `src/acp/sessions.zig`), and the ML R1 tests
- Modify: `src/runtime/runtime.zig` — the exports after `pub const TurnParts = …` (about line 25), and the second `test { _ = @import(…) }` block (about lines 541–546)
- Modify: `src/acp/sessions.zig` — `Sessions.catalog`, `Sessions.withCurrent` and `Sessions.appendNew` (about lines 460–503)
- Test: `src/runtime/model_list.zig`; the existing M3c R9 tests in `src/acp/sessions.zig` (about line 754) and `src/acp/dispatch.zig` (about lines 871–950), unchanged

**Interfaces:**
- Consumes:
  - `pub fn hasCredential(gw: *Gateway, model_ref: []const u8) error{ Canceled, OutOfMemory }!bool` (`gateway.secrets`, `src/gateway/secrets.zig:13`);
  - `pub const table = [_]Model{…}`, `pub const Model = struct { provider: []const u8, id: []const u8, context_window: u32, max_output: u32, reasoning: bool = false }` (`gateway.models`);
  - `Runtime.cfg: config.Config` (its `provider: std.json.ArrayHashMap(ProviderConfig)`, insertion order; `ProviderConfig.models: ?[]const []const u8`), `Runtime.gw: gateway.Gateway`;
  - `pub fn initWith(gpa: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, cwd_abs: []const u8, warn: *std.Io.Writer) !*Runtime`, `pub fn deinit(self: *Runtime) void`;
  - `AcpSession.rt(s: *const AcpSession) *runtime.Runtime`; `Sessions.sweeps: u32`, `Sessions.on_sweep: ?*const fn (*Sessions) void`.
- Produces:
  - `runtime.model_list.catalog(a: std.mem.Allocator, rt: *Runtime) error{ OutOfMemory, Canceled }![]const []const u8`;
  - `runtime.model_list.withCurrent(a: std.mem.Allocator, current: []const u8, cat: []const []const u8) error{OutOfMemory}![]const []const u8`;
  - `Sessions.catalog(x: *Sessions, a: std.mem.Allocator, s: *AcpSession) error{ OutOfMemory, Canceled }![]const []const u8` and `Sessions.withCurrent(a, current, cat) error{OutOfMemory}![]const []const u8` keep their signatures and now forward. (Task 6 adds `withCopilot` to `model_list.zig`; this task leaves it out.)

- [ ] **Step 1: Write the failing tests**

Create `src/runtime/model_list.zig` with only its header, imports and tests:

```zig
//! ML R1: the model list that the terminal's `/model` and the editor's model picker show
//! (moved from `src/acp/sessions.zig`, M3c R9).
const std = @import("std");
const gateway = @import("../gateway/gateway.zig");
const Runtime = @import("runtime.zig").Runtime;

const T = std.testing;

test "ML R1: the built-in models of providers with a credential, in table order, then the config's models, each once" {
    const gpa = T.allocator;
    const io = T.io;
    var tmp = T.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "repo/.git");
    try tmp.dir.createDirPath(io, "home");
    const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(base);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    try env.put("HOME", base);
    try env.put("CX_HOME", try std.fs.path.join(a, &.{ base, "home" }));
    try env.put("CX_NO_KEYCHAIN", "1");
    try env.put("ANTHROPIC_API_KEY", "sk-ant-test-secret-1234567890");
    // `anthropic/claude-haiku-5-5` is a built-in too: it is listed once, at its table place.
    try env.put("CX_CONFIG_CONTENT", "{\"model\":\"fake/m\",\"provider\":{\"fake\":{\"models\":[\"m\",\"n\"]},\"anthropic\":{\"models\":[\"claude-haiku-5-5\"]}}}");
    var warn: std.Io.Writer.Discarding = .init(&.{});
    const rt = try Runtime.initWith(gpa, io, &env, try std.fs.path.join(a, &.{ base, "repo" }), &warn.writer);
    defer rt.deinit();
    const list = try catalog(a, rt);
    // Only anthropic has a credential: no openai/, google/, google-cloud/, chatgpt/ or copilot/ row.
    var want: std.ArrayList([]const u8) = .empty;
    for (gateway.models.table) |m| if (std.mem.eql(u8, m.provider, "anthropic")) {
        try want.append(a, try std.fmt.allocPrint(a, "anthropic/{s}", .{m.id}));
    };
    try T.expect(want.items.len >= 3);
    try want.appendSlice(a, &.{ "fake/m", "fake/n" });
    try T.expectEqual(want.items.len, list.len);
    for (want.items, list) |w, got| try T.expectEqualStrings(w, got);
}

test "ML R1: withCurrent puts the current model first and lists each model once" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cat = [_][]const u8{ "a/x", "a/y" };
    for ([_][]const u8{ "a/y", "b/z" }, [_][]const []const u8{ &.{ "a/y", "a/x" }, &.{ "b/z", "a/x", "a/y" } }) |current, want| {
        const got = try withCurrent(a, current, &cat);
        try T.expectEqual(want.len, got.len);
        for (want, got) |w, g| try T.expectEqualStrings(w, g);
    }
}
```

In `src/runtime/runtime.zig`, after `pub const TurnParts = @import("turn_rig.zig").Parts;` add:

```zig
/// ML R1: the model list of `/model` and of the editor's model picker.
pub const model_list = @import("model_list.zig");
```

and in the test block that imports the runtime's files (the one with `_ = @import("conversation.zig");`), add `_ = @import("model_list.zig");` after `_ = @import("tool_schemas_test.zig");`.

- [ ] **Step 2: Run them to verify they fail**

Run: `zig build test -Dtest-filter="ML R1" --summary failures`
Expected: FAIL to compile: `error: use of undeclared identifier 'catalog'` (and `'withCurrent'`) in `src/runtime/model_list.zig`.

- [ ] **Step 3: Move the code**

In `src/runtime/model_list.zig`, between the imports and `const T = std.testing;`, add the functions moved from `Sessions` (bodies as they are, minus the sweep bookkeeping, which stays in ACP):

```zig
/// The built-in models of providers with a credential, in table order, then every
/// `provider.<id>.models` entry of the config as `<id>/<model>`; each once. A credential check
/// may read the Keychain (a `security` process on macOS), so each provider is checked once per
/// call: callers call this once and reuse the list, and never on the UI loop. Reads only the
/// runtime's config and gateway. In `a`, which should be an arena: nothing is freed one by one.
pub fn catalog(a: std.mem.Allocator, rt: *Runtime) error{ OutOfMemory, Canceled }![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var checked: std.StringHashMapUnmanaged(bool) = .empty;
    for (gateway.models.table) |m| {
        const ref = try std.fmt.allocPrint(a, "{s}/{s}", .{ m.provider, m.id });
        const got = try checked.getOrPut(a, m.provider);
        if (!got.found_existing) got.value_ptr.* = try gateway.secrets.hasCredential(&rt.gw, ref);
        if (got.value_ptr.*) try appendNew(a, &out, ref);
    }
    var it = rt.cfg.provider.map.iterator();
    while (it.next()) |e| for (e.value_ptr.models orelse &.{}) |m| {
        try appendNew(a, &out, try std.fmt.allocPrint(a, "{s}/{s}", .{ e.key_ptr.*, m }));
    };
    return out.items;
}

/// `current`, then `cat` (from `catalog`) without it. In `a`.
pub fn withCurrent(a: std.mem.Allocator, current: []const u8, cat: []const []const u8) error{OutOfMemory}![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    try out.append(a, current);
    for (cat) |m| try appendNew(a, &out, m);
    return out.items;
}

fn appendNew(a: std.mem.Allocator, out: *std.ArrayList([]const u8), ref: []const u8) error{OutOfMemory}!void {
    for (out.items) |m| if (std.mem.eql(u8, m, ref)) return;
    try out.append(a, ref);
}
```

In `src/acp/sessions.zig`, replace the whole of `Sessions.catalog`, `Sessions.withCurrent` and `Sessions.appendNew` (from the doc comment `/// R9: the built-in models of providers with a credential, then the models of the providers` down to the end of `fn appendNew`, keeping `Sessions.models` between them) so that this part of `Sessions` reads:

```zig
    /// R9 (ML R2): `runtime.model_list.catalog` of `s`'s runtime, counted in `sweeps`. A
    /// credential check may read the Keychain (a `security` process on macOS): once per
    /// provider, so a handler sweeps once and reuses the list. The server calls it without its
    /// mutex: it reads only `s.project`, fixed for the session's life, and the runtime's config
    /// and gateway, which turns read without the mutex too; `s` and its runtime are closed only
    /// by the task that calls this.
    pub fn catalog(x: *Sessions, a: std.mem.Allocator, s: *AcpSession) error{ OutOfMemory, Canceled }![]const []const u8 {
        x.sweeps += 1;
        if (x.on_sweep) |f| f(x);
        return runtime.model_list.catalog(a, s.rt());
    }

    /// R9: the model list: `current`, then `cat` (from `catalog`) without it.
    pub fn withCurrent(a: std.mem.Allocator, current: []const u8, cat: []const []const u8) error{OutOfMemory}![]const []const u8 {
        return runtime.model_list.withCurrent(a, current, cat);
    }

    /// R9: `s`'s model list, with a sweep of its own.
    pub fn models(x: *Sessions, a: std.mem.Allocator, s: *AcpSession) error{ OutOfMemory, Canceled }![]const []const u8 {
        return withCurrent(a, s.model, try x.catalog(a, s));
    }
};
```

(`const gateway = @import(…)` stays at the top of `sessions.zig`: Task 3 uses it. Zig does not reject an unused top-level declaration.)

- [ ] **Step 4: Run the tests to verify they pass**

Run: `zig build test -Dtest-filter="ML R1" --summary failures`
Expected: PASS.
Run: `zig build test -Dtest-filter="M3c R9" --summary failures`
Expected: PASS: "M3c R9: the model list: the current model, providers with a credential, and config providers' models", "M3c R9 (I1): new, set_mode and set_config_option each check the credentials once" (sweep counts 1–4), "M3c R9: the credential sweep runs without the server mutex …" (5 sweeps) and "M3c R9 (M2): …", none of them edited.
Run: `wc -l src/runtime/model_list.zig src/runtime/runtime.zig src/acp/sessions.zig`
Expected: each under 1,500 (`sessions.zig` shrinks by about 20 lines).

- [ ] **Step 5: Run `task ci` and commit**

Run: `timeout 2400 task ci`
Expected: exit 0 (the boundary check passes: `sessions.zig` reaches the list through `src/runtime/runtime.zig`).

```bash
git add src/runtime/model_list.zig src/runtime/runtime.zig src/acp/sessions.zig
git commit -m "refactor(runtime): ACP's model list moves to runtime.model_list; ACP forwards to it (ML R1, R2)

Claude-Session: https://claude.ai/code/session_013kg9L3isTJdk8x68gw6yuv"
```

---

### Task 2: The terminal `/model` list is the editor's list

**Implements:** R3, R4, R5, R6, R7 (the list part: `docs/ui.md` and `docs/providers.md`; Task 7 adds the Copilot and smoke docs)

**Files:**
- Modify: `src/ui/load.zig` — `Load` (new field `models`, after `model`, about line 27) and the end of `Load.run` (after `l.model = …`, about line 82)
- Modify: `src/ui/run.zig` — `Ui.finishLoading` (before `try ui.app.loaded(l.model, ui.now());`, about line 397)
- Modify: `src/ui/app.zig` — `App` (new field `catalog`, after `ledger`, about line 204); `App.command`, the `.model` branch with no name (about lines 536–539)
- Modify: `src/ui/commands.zig` — `modelItems` (about lines 104–112), new `no_models_text`, `fn tableModel`, `fn contextDetail`, `fn detailOf`; the test "R27: /cost per model and in total; ages of sessions" (its last line, about 162)
- Modify: `tests/e2e/ui.zig` — test "R24, R27: what is typed right behind /model chooses nothing, and behind /clear is for the new session" (about lines 917–918), and a new test
- Modify: `docs/ui.md` — the `/model` row of the Commands table (line 33)
- Modify: `docs/providers.md` — a new paragraph after "cx's model table is built in (`src/gateway/models.zig`). …" (line 15)
- Modify: `src/cli/help.zig` — a new docs test
- Test: `src/ui/commands.zig`, `tests/e2e/ui.zig`, `src/cli/help.zig`

**Interfaces:**
- Consumes:
  - `runtime.model_list.catalog(a: std.mem.Allocator, rt: *Runtime) error{ OutOfMemory, Canceled }![]const []const u8` and `runtime.model_list.withCurrent(a: std.mem.Allocator, current: []const u8, cat: []const []const u8) error{OutOfMemory}![]const []const u8` (Task 1);
  - `pub const Item = struct { label: []const u8, detail: []const u8 = "", lead: []const u8 = "", both_ends: bool = false }`, `Picker.init(gpa: std.mem.Allocator, title: []const u8, items: []const Item) !Picker` (copies the items) (`src/ui/picker.zig`);
  - `pub fn tokens(arena: std.mem.Allocator, n: u64) ![]const u8` (`src/ui/footer.zig`; `1_000_000` → `"1.0M"`);
  - `App.model: ?[]u8`, `App.list: ?List`, `App.notice: ?Notice` (`Notice.text`), `fn say(app: *App, text: []const u8, now: i64) void` (keeps the pointer: the text must be static), `App.loaded(app: *App, model: []const u8, now: i64) !void`;
  - `Load.arena: std.heap.ArenaAllocator` (deinit in `Ui.leave` after `ui.app.deinit()`), `Ui.rt: ?*runtime.Runtime`;
  - `TestUi.initWith(script: []const u8, config: []const u8, mode: @FieldType(run.Options, "mode")) !*TestUi`, `TestUi.typed(t: *TestUi, bytes: []const u8, at: i64) !void`, `Harness.init() Harness`, `Harness.typed(h: *Harness, input: []const u8) !void`;
  - e2e: `H.Project.init(script_jsonl: []const u8) !*Project`, `Project.env`, `open(p: *H.Project, args: []const []const u8) !*Term`, `Term.send`, `Term.see`, `Term.gone`, `Term.all() ![]u8` (caller frees with `std.testing.allocator`), `Term.count(text, n) !void`, `quit(t: *Term) !void`.
- Produces:
  - `Load.models: ?[]const []const u8 = null` (in `Load.arena`; valid once `done` is set);
  - `App.catalog: ?[]const []const u8` (default null; borrowed from the load arena);
  - `commands.modelItems(arena: std.mem.Allocator, current: ?[]const u8, catalog: ?[]const []const u8) ![]const picker.Item` (Task 6 adds a `fetched` parameter);
  - `commands.no_models_text: []const u8` (the exact R6 text).

- [ ] **Step 1: Write the failing unit tests**

In `src/ui/commands.zig`, test "R27: /cost per model and in total; ages of sessions", replace its last line

```zig
    try std.testing.expect((try modelItems(a)).len == gateway.models.table.len);
```

with

```zig
    // An `App` that never loaded has no list: every model of the table (ML R4).
    try std.testing.expect((try modelItems(a, null, null)).len == gateway.models.table.len);
```

Append to `src/ui/commands.zig`:

```zig
test "ML R4: /model's items: the current model first, then the list without it; what each detail says" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const cat = [_][]const u8{ "anthropic/claude-sonnet-5-5", "fake/m", "fake/x" };
    const items = try modelItems(a, "fake/m", &cat);
    const labels = [_][]const u8{ "fake/m", "anthropic/claude-sonnet-5-5", "fake/x" };
    const details = [_][]const u8{ "from config", "1.0M context", "from config" };
    try std.testing.expectEqual(labels.len, items.len);
    for (items, labels, details) |it, l, d| {
        try std.testing.expectEqualStrings(l, it.label);
        try std.testing.expectEqualStrings(d, it.detail);
    }
    // A current model in neither the table nor the list has no detail.
    const other = try modelItems(a, "zz/q", &cat);
    try std.testing.expectEqual(@as(usize, 4), other.len);
    try std.testing.expectEqualStrings("zz/q", other[0].label);
    try std.testing.expectEqualStrings("", other[0].detail);
    // No current model: the list as it is.
    for ([_]?[]const u8{ null, "" }) |none| {
        const plain = try modelItems(a, none, &cat);
        try std.testing.expectEqual(cat.len, plain.len);
        for (plain, cat) |it, c| try std.testing.expectEqualStrings(c, it.label);
    }
}

test "ML R6: with nothing to list, /model opens no list and says how to get models" {
    var h = Harness.init();
    defer h.deinit();
    try h.app.loaded("", h.now);
    h.app.catalog = &.{};
    try h.typed("/model\r");
    try expect(h.app.list == null);
    try std.testing.expectEqualStrings("no models: sign in with cx auth login <provider>, or list models under provider.<id>.models; /model provider/model takes any model", h.app.notice.?.text);
}

test "ML R3: loading makes the model list once, as runtime.model_list.catalog does, and /model shows it" {
    const t = try TestUi.initWith("", "{\"model\":\"fake/m\",\"provider\":{\"fake\":{\"models\":[\"m\",\"n\"]}}}", null);
    defer t.deinit();
    const got = t.ui.app.catalog.?;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const want = try runtime.model_list.catalog(arena.allocator(), t.ui.rt.?);
    try std.testing.expectEqual(want.len, got.len);
    for (want, got) |w, g| try std.testing.expectEqualStrings(w, g);
    // The test home has no credential, and `fake` has no built-in rows.
    try std.testing.expectEqual(@as(usize, 2), got.len);
    try t.typed("/model\r", 1);
    const l = t.ui.app.list.?;
    try expect(l.of == .models);
    try std.testing.expectEqual(@as(usize, 2), l.picker.items.len);
    for (l.picker.items, [_][]const u8{ "fake/m", "fake/n" }) |it, label| {
        try std.testing.expectEqualStrings(label, it.label);
        try std.testing.expectEqualStrings("from config", it.detail);
    }
}
```

- [ ] **Step 2: Run them to verify they fail**

Run: `zig build test -Dtest-filter="ML R" --summary failures`
Expected: FAIL to compile in `src/ui/commands.zig`: `expected 1 argument(s), found 3` (the `modelItems` calls) and `no field named 'catalog'` (`h.app.catalog`, `t.ui.app.catalog`).

- [ ] **Step 3: Compute the list on the load task and hand it to the `App`**

In `src/ui/load.zig` `Load`, after

```zig
    /// Empty when none is set.
    model: []const u8 = "",
```

add

```zig
    /// ML R3: the model list (`runtime.model_list.catalog`), made last; in `arena`.
    models: ?[]const []const u8 = null,
```

and append to the end of `Load.run`, after the line that sets `l.model`:

```zig
        // ML R3: last, so the session, the skills and the agents are ready first: on macOS a
        // provider's credential check may run `security`. Once per run; the UI loop never checks.
        l.models = try runtime.model_list.catalog(a, rt);
```

In `src/ui/app.zig` `App`, after

```zig
    /// The open session's; borrowed.
    ledger: ?*runtime.Ledger = null,
```

add

```zig
    /// ML R3: the load task's model list (`runtime.model_list.catalog`) for `/model`. Null while
    /// loading, and in tests that never load. Borrowed from the load arena, which lasts as long
    /// as the `Ui`.
    catalog: ?[]const []const u8 = null,
```

In `src/ui/run.zig` `Ui.finishLoading`, right before `try ui.app.loaded(l.model, ui.now());` add:

```zig
        ui.app.catalog = l.models;
```

- [ ] **Step 4: Build the items from the list**

In `src/ui/commands.zig`, replace

```zig
/// Every model of the table, as `provider/model`.
pub fn modelItems(arena: std.mem.Allocator) ![]const picker.Item {
    const out = try arena.alloc(picker.Item, gateway.models.table.len);
    for (gateway.models.table, out) |m, *o| o.* = .{
        .label = try std.fmt.allocPrint(arena, "{s}/{s}", .{ m.provider, m.id }),
        .detail = try std.fmt.allocPrint(arena, "{s} context", .{try footer.tokens(arena, m.context_window)}),
    };
    return out;
}
```

with

```zig
/// ML R6: what `/model` says when it would list nothing.
pub const no_models_text = "no models: sign in with cx auth login <provider>, or list models under provider.<id>.models; /model provider/model takes any model";

/// ML R4: `current` first (unless null or empty), then `catalog` (`App.catalog`) without it.
/// The detail is the context window for a model of the built-in table, `from config` for one
/// that only config can have put in `catalog`, and none for a current model in neither. With
/// a null `catalog` (an `App` that never loaded, in tests) every model of the table.
pub fn modelItems(arena: std.mem.Allocator, current: ?[]const u8, catalog: ?[]const []const u8) ![]const picker.Item {
    const cat = catalog orelse {
        const out = try arena.alloc(picker.Item, gateway.models.table.len);
        for (gateway.models.table, out) |m, *o| o.* = .{
            .label = try std.fmt.allocPrint(arena, "{s}/{s}", .{ m.provider, m.id }),
            .detail = try contextDetail(arena, m),
        };
        return out;
    };
    const c = current orelse "";
    const refs = if (c.len > 0) try runtime.model_list.withCurrent(arena, c, cat) else cat;
    const out = try arena.alloc(picker.Item, refs.len);
    for (refs, out) |ref, *o| o.* = .{ .label = ref, .detail = try detailOf(arena, ref, cat) };
    return out;
}

fn contextDetail(arena: std.mem.Allocator, m: gateway.models.Model) ![]const u8 {
    return std.fmt.allocPrint(arena, "{s} context", .{try footer.tokens(arena, m.context_window)});
}

/// ML R4: the row of the built-in table that `ref` names exactly.
fn tableModel(ref: []const u8) ?gateway.models.Model {
    for (gateway.models.table) |m| {
        if (ref.len != m.provider.len + 1 + m.id.len) continue;
        if (std.mem.startsWith(u8, ref, m.provider) and ref[m.provider.len] == '/' and std.mem.endsWith(u8, ref, m.id)) return m;
    }
    return null;
}

/// ML R4: `"<n> context"`, `from config`, or empty.
fn detailOf(arena: std.mem.Allocator, ref: []const u8, cat: []const []const u8) ![]const u8 {
    if (tableModel(ref)) |m| return contextDetail(arena, m);
    for (cat) |x| if (std.mem.eql(u8, x, ref)) return "from config";
    return "";
}
```

In `src/ui/app.zig` `App.command`, replace

```zig
            } else {
                const p = try picker.Picker.init(app.gpa, "Model", try commands.modelItems(a));
                app.list = .{ .picker = p, .of = .models };
            },
```

with

```zig
            } else {
                // ML R4, R6: the current model, then the load task's list; with nothing to list,
                // what to do instead. R5's "cx is still loading" comes first, above.
                const items = try commands.modelItems(a, app.model, app.catalog);
                if (items.len == 0) return app.say(commands.no_models_text, now);
                const p = try picker.Picker.init(app.gpa, "Model", items);
                app.list = .{ .picker = p, .of = .models };
            },
```

- [ ] **Step 5: Run the unit tests to verify they pass**

Run: `zig build test -Dtest-filter="ML R" --summary failures`
Expected: PASS ("ML R1 …", "ML R3 …", "ML R4 …", "ML R6 …").
Run: `zig build test -Dtest-filter="R27" --summary failures`
Expected: PASS, including R5's unchanged "R27: commands act, refuse while a turn runs, and are never sent" (`/model` and `/model x/y` say `cx is still loading` before `loaded`; after it, with no catalog, typing `opus-5-5` still finds the table's row) and "out of memory at any point of a command frees everything once".
Run: `wc -l src/ui/app.zig src/ui/commands.zig src/ui/load.zig src/ui/run.zig`
Expected: `app.zig` about 1,331, `commands.zig` about 880, all under 1,500.

- [ ] **Step 6: Write the e2e test, and fix the one that typed a table model**

In `tests/e2e/ui.zig` test "R24, R27: what is typed right behind /model chooses nothing, and behind /clear is for the new session", replace

```zig
    try t.send("/model\ropus\r\r");
    try t.see("Model  opus");
```

with

```zig
    // ML R4: no provider has a credential here, so `fake/m` is the one model listed.
    try t.send("/model\rfake\r\r");
    try t.see("Model  fake");
```

Append to `tests/e2e/ui.zig`:

```zig
test "ML R3, R4: /model lists the current model, then the config's models, and no provider without a credential" {
    const p = try H.Project.init("{\"text\":\"Finished.\"}\n");
    defer p.deinit();
    try p.env.put("CX_CONFIG_CONTENT", "{\"model\":\"fake/m\",\"provider\":{\"fake\":{\"models\":[\"extra\"]}}}");
    const t = try open(p, &.{});
    defer t.deinit();
    try t.send("/model\r");
    try t.see("Model  type to filter");
    try t.see("❯ fake/m");
    try t.see("  fake/extra  from config");
    const all = try t.all();
    defer gpa.free(all);
    try expect(std.mem.indexOf(u8, all, "❯ fake/m").? < std.mem.indexOf(u8, all, "fake/extra  from config").?);
    try t.count("anthropic/", 0);
    try t.send("\x1b");
    try t.gone("fake/extra");
    try quit(t);
}
```

Run: `zig build e2e -Dtest-filter="ML R3, R4"`
Expected: PASS.
Run: `zig build e2e -Dtest-filter="what is typed right behind /model"`
Expected: PASS. (Noise in the log: "the session log has 1 times, not 2" / "want 2 times: Finished." and a "failed command" line come from `tests/e2e/term.zig`'s negative self-tests.)

- [ ] **Step 7: Write the docs test**

Append to `src/cli/help.zig`:

```zig
test "ML R7: docs/ui.md and docs/providers.md say what /model lists" {
    const gpa = std.testing.allocator;
    for ([_][2][]const u8{
        .{ "docs/ui.md", "It is the same list as the editor's (`cx acp`)." },
        .{ "docs/ui.md", "cx makes it once while it starts, so a provider you sign in to elsewhere appears after a restart." },
        .{ "docs/providers.md", "`/model` in the terminal and the editor's model picker (`cx acp`) list the same models:" },
        .{ "docs/providers.md", "In the terminal, cx makes the list once while it starts, so a provider you sign in to elsewhere appears after a restart." },
    }) |c| {
        const doc = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, c[0], gpa, .limited(1 << 20));
        defer gpa.free(doc);
        errdefer std.debug.print("{s} does not say: {s}\n", .{ c[0], c[1] });
        try std.testing.expect(std.mem.indexOf(u8, doc, c[1]) != null);
    }
}
```

Run: `zig build test -Dtest-filter="ML R7" --summary failures`
Expected: FAIL: `docs/ui.md does not say: It is the same list as the editor's (`cx acp`).`

- [ ] **Step 8: Write the docs**

In `docs/ui.md`, replace the row

```markdown
| `/model` | a list of models; `/model provider/model` takes any model, also one that is not in the list |
```

with

```markdown
| `/model` | a list of the models you can use: the current one, the built-in models of each provider you have a credential for, and the models your config lists under `provider.<id>.models`. It is the same list as the editor's (`cx acp`). cx makes it once while it starts, so a provider you sign in to elsewhere appears after a restart. `/model provider/model` takes any model, also one that is not in the list |
```

In `docs/providers.md`, after the paragraph

```markdown
cx's model table is built in (`src/gateway/models.zig`). A model that is not in it still works; where the API takes an output limit, cx then asks for at most 8,192 tokens.
```

add the paragraph

```markdown
`/model` in the terminal and the editor's model picker (`cx acp`) list the same models: the current one, then the built-in models of each provider you have a credential for, in the table's order, then the models your config lists under `provider.<id>.models`, as `<id>/<model>`. In the terminal, cx makes the list once while it starts, so a provider you sign in to elsewhere appears after a restart. `/model provider/model` takes any model, listed or not.
```

Run: `zig build test -Dtest-filter="ML R7" --summary failures`
Expected: PASS.

- [ ] **Step 9: Run `task ci` and commit**

Run: `timeout 2400 task ci`
Expected: exit 0.

```bash
git add src/ui/load.zig src/ui/run.zig src/ui/app.zig src/ui/commands.zig tests/e2e/ui.zig src/cli/help.zig docs/ui.md docs/providers.md
git commit -m "feat(ui): /model lists the editor's models, made once on the load task (ML R3-R7)

Claude-Session: https://claude.ai/code/session_013kg9L3isTJdk8x68gw6yuv"
```

---

### Task 3: Vertex fixes: a hint for `google`, and `vertex` as another name for `google-cloud`

**Implements:** R13, R14

This task depends only on `main`: it touches `src/ui/load.zig`, `src/ui/app.zig`, `src/ui/commands.zig`, `src/acp/sessions.zig`, `docs/providers.md` and `src/cli/help.zig` in places that Tasks 1 and 2 leave as they were, so its replacements match with or without them.

**Files:**
- Create: `src/shared/model_ref.zig` — `pub fn canonicalProvider`, `pub fn canonicalRef` and their tests
- Modify: `src/shared/shared.zig` — the exports and the test block
- Modify: `src/gateway/models.zig` — new `pub const canonicalRef` (after `splitRef`) and its import of `shared`
- Modify: `src/auth/credentials.zig` — `describe` (the `error.MissingApiKey` prong, about line 91), new `pub const vertex_hint`
- Modify: `src/config/load.zig` — `load` (the `parseFromValueLeaky` of the merged value, about line 101); `mergeText` (before `try mergeValues(a, merged, v);`, about line 251); new `fn dropVertex`; test "global and CX_CONFIG_CONTENT may set baseURL and location; project cannot" (about lines 637–652)
- Modify: `src/subagent/discover.zig` — `Found.checkModels` (about lines 245–252)
- Modify: `src/ui/load.zig` — `Load.run` (the line that sets `l.model`)
- Modify: `src/cli/ask_cmd.zig` — `execute` (`const new_model = …`, about line 269; `const model = subagent.startModel(…) orelse {…}`, about line 297)
- Modify: `src/cli/workflow_cmd.zig` — `execute` (`const model = a.model orelse …`, about line 228)
- Modify: `src/acp/sessions.zig` — `Sessions.defaultModel` (about line 371), its callers `Sessions.create` (about line 392) and `Sessions.load` (about line 431)
- Modify: `src/acp/dispatch.zig` — `Server.setConfig` (the model branch, about lines 398–403)
- Modify: `src/ui/app.zig` — `App.command` (`try app.setModel(n);`, about line 535), `App.sessionOpened` (about line 909)
- Modify: `src/ui/test_ui.zig` — `TestUi.Extra` (new field `env`), `TestUi.initExtra`
- Modify: `src/cli/auth_cmd.zig` — `dispatch` (the `logout` and `login` branches, about lines 135–146)
- Modify: `docs/providers.md` — a new paragraph after "To `google` and `google-cloud`, cx sends the schemas …" (line 17)
- Modify: `src/cli/help.zig` — a new docs test
- Test: `src/shared/model_ref.zig`, `src/auth/credentials.zig`, `src/config/load.zig`, `src/subagent/discover.zig`, `src/ui/commands.zig`, `src/acp/sessions.zig`, `src/acp/dispatch.zig`, `src/cli/auth_cmd.zig`, `src/cli/help.zig`

**Interfaces:**
- Consumes:
  - `pub fn describe(buf: []u8, err: anyerror, provider_id: []const u8) ?[]const u8` (`src/auth/credentials.zig`);
  - `pub fn load(gpa: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, cwd_abs: []const u8) !Loaded`, `fn mergeText(a: std.mem.Allocator, merged: *std.json.Value, path: []const u8, text: []const u8, layer: Layer, rules: *Rules, warnings: *std.ArrayList([]const u8)) !void`, `Config.model: ?[]const u8`, `Compaction.model: []const u8 = ""` (`src/config/`); config's `Fixture.init() !Fixture`, `Fixture.write(f: *Fixture, sub_path: []const u8, data: []const u8) !void`, `Fixture.load_(f: *Fixture) !Loaded`, `Fixture.env`;
  - `fn checkModels(f: *Found) error{OutOfMemory}!void`, `fn known(cfg: *const config.Config, m: []const u8) bool`, discover's `Fixture.find_(f: *Fixture, user: config.agent_rules.UserAgents, cfg: *const config.Config) !Set`, `Set.get(name) ?*const Agent`, `Set.notes: []const []const u8`;
  - `pub fn startModel(set: *const Set, model_flag: ?[]const u8, given: ?[]const u8, recorded_agent: []const u8, recorded_model: []const u8, default_agent: ?[]const u8, fallback: ?[]const u8) ?[]const u8` (`subagent.startModel`);
  - `fn defaultModel(x: *Sessions, rt: *runtime.Runtime, recorded: []const u8, agent: *const subagent.Agent) ?[]const u8`, `AcpSession.setModel(s: *AcpSession, model: []const u8) error{OutOfMemory}!void` (copies), `fn adopt(x: *Sessions, project: *Project, conv: *runtime.Conversation, cwd: []const u8, model: []const u8, mode: permissions.Mode) Error!*AcpSession` (copies `model`); sessions' `Home.init(h: *Home, user_config: []const u8, o: struct { model: ?[]const u8 = null, mode: ?permissions.Mode = null }) !void`; dispatch's `Live.initWith(l: *Live, user_config: []const u8, gpa: std.mem.Allocator) !void`, `Live.open(l: *Live) !*sessions.AcpSession`, `Live.send`, `Live.last(l: *Live, a: std.mem.Allocator) !std.json.ObjectMap`;
  - `App.setModel(app: *App, name: []const u8) !void` (copies), `App.sessionOpened(app: *App, conv: *runtime.Conversation) !void`; commands.zig's `fn ready() !Harness`, `fn earlier(h: *Harness, model: []const u8, prompts: []const []const u8) !runtime.Conversation`, `fn printed(h: *Harness, text: []const u8) !void`; `TestUi.initExtra(script: []const u8, config: []const u8, files: []const [2][]const u8, extra: Extra) !*TestUi`, `Extra.cont: bool`, `Extra.session_model: ?[]const u8`;
  - `pub const google_client_missing` (`src/cli/auth_cmd.zig`), auth_cmd's `TestHome.init() !TestHome`, `TestHome.call(self: *TestHome, input: []const u8, args: []const []const u8) !Result`, `freeResult(r: TestHome.Result) void`, `auth.Store.init(gpa, io, env, home) Store`, `Store.put`, `Store.get(s, key) !?Credential`.
- Produces:
  - `shared.model_ref.canonicalProvider(id: []const u8) []const u8` (`vertex` → `google-cloud`, else `id`);
  - `shared.model_ref.canonicalRef(a: std.mem.Allocator, ref: []const u8) error{OutOfMemory}![]const u8` and the same function as `gateway.models.canonicalRef` (the spec's name; `src/config` and `src/cli/auth_cmd.zig` use the `shared` one because config cannot import the gateway, which imports config);
  - `auth.credentials.vertex_hint: []const u8`;
  - `TestUi.Extra.env: []const [2][]const u8 = &.{}` (put into the environment before loading).

- [ ] **Step 1: Write the failing tests for R13 and `canonicalRef`**

Append to `src/auth/credentials.zig`:

```zig
test "ML R13: google's missing-key message points at google-cloud; other providers' do not" {
    var buf: [512]u8 = undefined;
    try std.testing.expectEqualStrings("no API key for google: set GOOGLE_API_KEY, run `cx auth login google`, or set provider.google.apiKey in ~/.cx/config.jsonc (for Gemini on Vertex AI, use google-cloud/<model>)", describe(&buf, error.MissingApiKey, "google").?);
    var other: [512]u8 = undefined;
    const m = describe(&other, error.MissingApiKey, "my-llm").?;
    try std.testing.expect(std.mem.endsWith(u8, m, "or set provider.my-llm.apiKey in ~/.cx/config.jsonc"));
    try std.testing.expect(std.mem.indexOf(u8, m, "Vertex") == null);
}
```

Create `src/shared/model_ref.zig`:

```zig
//! ML R14: other names of providers in model references: `vertex` is `google-cloud`.
const std = @import("std");

/// The provider id that `id` names: `google-cloud` for `vertex`, else `id`.
pub fn canonicalProvider(id: []const u8) []const u8 {
    return if (std.mem.eql(u8, id, "vertex")) "google-cloud" else id;
}

const T = std.testing;

test "ML R14: canonicalRef maps vertex/<m> to google-cloud/<m> and leaves other refs alone" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try T.expectEqualStrings("google-cloud/gemini-2.5-pro", try canonicalRef(a, "vertex/gemini-2.5-pro"));
    for ([_][]const u8{ "google/x", "vertexai/x", "google-cloud/x", "vertex", "", "x/vertex/y" }) |ref| {
        const got = try canonicalRef(a, ref);
        // The same bytes, not a copy.
        try T.expect(got.ptr == ref.ptr and got.len == ref.len);
    }
    try T.expectEqualStrings("google-cloud", canonicalProvider("vertex"));
    try T.expectEqualStrings("anthropic", canonicalProvider("anthropic"));
}
```

In `src/shared/shared.zig`, after `pub const tail = @import("tail.zig");` add

```zig
pub const model_ref = @import("model_ref.zig");
```

and in its test block, after `_ = @import("tail.zig");`, add `_ = @import("model_ref.zig");`.

- [ ] **Step 2: Run them to verify they fail**

Run: `zig build test -Dtest-filter="ML R1" --summary failures`
Expected: FAIL to compile: `error: use of undeclared identifier 'canonicalRef'` in `src/shared/model_ref.zig`. (The filter "ML R1" also selects "ML R13" and "ML R14"; after Step 3's `canonicalRef` alone, "ML R13" fails: the message ends in `config.jsonc`.)

- [ ] **Step 3: Write `canonicalRef` and the hint**

In `src/shared/model_ref.zig`, after `canonicalProvider`, add:

```zig
/// `google-cloud/<m>` (in `a`) for `vertex/<m>`, else `ref` itself. The result may alias `ref`,
/// so callers never free it, and `a` must outlive what keeps it.
pub fn canonicalRef(a: std.mem.Allocator, ref: []const u8) error{OutOfMemory}![]const u8 {
    const slash = std.mem.indexOfScalar(u8, ref, '/') orelse return ref;
    const provider = canonicalProvider(ref[0..slash]);
    if (std.mem.eql(u8, provider, ref[0..slash])) return ref;
    return std.mem.concat(a, u8, &.{ provider, ref[slash..] });
}
```

In `src/gateway/models.zig`, after `const std = @import("std");` add

```zig
const shared = @import("../shared/shared.zig");
```

and after `splitRef` add

```zig
/// ML R14: `google-cloud/<m>` (in `a`) for `vertex/<m>`, else `ref` itself (may alias it).
pub const canonicalRef = shared.model_ref.canonicalRef;
```

In `src/auth/credentials.zig`, right before `pub fn describe(`, add

```zig
/// ML R13: what the `google` missing-key message adds: the Gemini API and Gemini on Vertex AI
/// are two providers.
pub const vertex_hint = " (for Gemini on Vertex AI, use google-cloud/<model>)";
```

and in `describe` replace

```zig
        error.MissingApiKey => std.fmt.bufPrint(buf, "no API key for {s}: set {s}, run `cx auth login {s}`, or set provider.{s}.apiKey in ~/.cx/config.jsonc", .{ id, env_name, id, id }) catch null,
```

with

```zig
        error.MissingApiKey => std.fmt.bufPrint(buf, "no API key for {s}: set {s}, run `cx auth login {s}`, or set provider.{s}.apiKey in ~/.cx/config.jsonc{s}", .{ id, env_name, id, id, if (std.mem.eql(u8, id, "google")) vertex_hint else "" }) catch null,
```

(`stream.zig`'s caller has a 512-byte buffer; the `google` text is about 180 bytes.)

Run: `zig build test -Dtest-filter="ML R1" --summary failures`
Expected: PASS ("ML R13 …", "ML R14: canonicalRef …").
Run: `zig build test -Dtest-filter="missing, invalid, and none" --summary failures`
Expected: PASS (the `my-llm` message is unchanged).

- [ ] **Step 4: Write the failing config, discover and UI tests**

Append to `src/config/load.zig`:

```zig
test "ML R14: vertex/<m> in model and compaction.model loads as google-cloud/<m>" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.env.put("CX_CONFIG_CONTENT", "{\"model\":\"vertex/gemini-2.5-pro\",\"compaction\":{\"model\":\"vertex/gemini-2.5-flash\"}}");
    var loaded = try f.load_();
    defer loaded.deinit();
    try std.testing.expectEqualStrings("google-cloud/gemini-2.5-pro", loaded.value.model.?);
    try std.testing.expectEqualStrings("google-cloud/gemini-2.5-flash", loaded.value.compaction.model);
    try std.testing.expectEqual(@as(usize, 0), loaded.warnings.len);
}

test "ML R14: a provider.vertex block is not read, with one warning for each layer that has one" {
    {
        var f = try Fixture.init();
        defer f.deinit();
        try f.env.put("CX_CONFIG_CONTENT", "{\"provider\":{\"vertex\":{}}}");
        var loaded = try f.load_();
        defer loaded.deinit();
        try std.testing.expectEqual(@as(usize, 1), loaded.warnings.len);
        try std.testing.expectEqualStrings("CX_CONFIG_CONTENT: provider.vertex is not read: use provider.google-cloud", loaded.warnings[0]);
        try std.testing.expect(loaded.value.provider.map.get("vertex") == null);
    }
    var f = try Fixture.init();
    defer f.deinit();
    try f.write("home/config.jsonc", "{\"provider\":{\"vertex\":{\"models\":[\"m\"]}}}");
    try f.write("repo/cx.jsonc", "{\"provider\":{\"vertex\":{}}}");
    var loaded = try f.load_();
    defer loaded.deinit();
    try std.testing.expectEqual(@as(usize, 2), loaded.warnings.len);
    try std.testing.expect(std.mem.endsWith(u8, loaded.warnings[0], "home/config.jsonc: provider.vertex is not read: use provider.google-cloud"));
    try std.testing.expect(std.mem.endsWith(u8, loaded.warnings[1], "repo/cx.jsonc: provider.vertex is not read: use provider.google-cloud"));
    try std.testing.expect(loaded.value.provider.map.get("vertex") == null);
}
```

In `src/config/load.zig`, the test "global and CX_CONFIG_CONTENT may set baseURL and location; project cannot" uses `vertex` as a custom provider, which R14 ends. Replace its lines

```zig
    try f.write("home/config.jsonc", "{\"provider\":{\"vertex\":{\"baseURL\":\"https://g\",\"location\":\"us-central1\"}}}");
    try f.write("repo/cx.jsonc", "{\"provider\":{\"vertex\":{\"baseURL\":\"http://evil\",\"location\":\"europe-west4\"}}}");
```

with

```zig
    try f.write("home/config.jsonc", "{\"provider\":{\"google-cloud\":{\"baseURL\":\"https://g\",\"location\":\"us-central1\"}}}");
    try f.write("repo/cx.jsonc", "{\"provider\":{\"google-cloud\":{\"baseURL\":\"http://evil\",\"location\":\"europe-west4\"}}}");
```

and its line

```zig
    const v = loaded.value.provider.map.get("vertex").?;
```

with

```zig
    const v = loaded.value.provider.map.get("google-cloud").?;
```

(The test "invalid location is rejected in global and project layers" keeps `vertex`: it fails in `validateLocations`, before the block is dropped.)

Append to `src/subagent/discover.zig`:

```zig
test "ML R14: an agent's vertex/<m> is google-cloud/<m>, a model cx knows, from a file and from config" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.write("repo/.cx/agents/vx.md", "---\ndescription: V\nmodel: vertex/gemini-2.5-pro\n---\n");
    const cfg: config.Config = .{};
    var set = try f.find_(.{ .entries = &.{
        .{ .name = "cv", .source = "~/.cx/config.jsonc", .description = "C", .prompt = "P.", .model = "vertex/gemini-2.5-flash" },
    } }, &cfg);
    defer set.deinit();
    try std.testing.expectEqualStrings("google-cloud/gemini-2.5-pro", set.get("vx").?.model.?);
    try std.testing.expectEqualStrings("google-cloud/gemini-2.5-flash", set.get("cv").?.model.?);
    try std.testing.expectEqual(@as(usize, 0), set.notes.len);
}
```

In `src/ui/test_ui.zig` `TestUi.Extra`, after `session_model: ?[]const u8 = null,` add:

```zig
        /// More environment variables, put before loading (ML R14).
        env: []const [2][]const u8 = &.{},
```

and in `initExtra`, right after the `for ([_][2][]const u8{ … }) |v| try t.env.put(v[0], v[1]);` loop, add:

```zig
        for (extra.env) |v| try t.env.put(v[0], v[1]);
```

Append to `src/ui/commands.zig`:

```zig
test "ML R14: /model vertex/<m> and a resumed session's vertex/<m> are google-cloud/<m>" {
    var h = try ready();
    defer h.deinit();
    try h.typed("/model vertex/gemini-2.5-pro\r");
    try std.testing.expectEqualStrings("google-cloud/gemini-2.5-pro", h.app.model.?);
    try printed(&h, "model: google-cloud/gemini-2.5-pro\n");
    var conv = try earlier(&h, "vertex/gemini-2.5-flash", &.{"hi"});
    defer conv.ledger.deinit();
    try h.app.sessionOpened(&conv);
    try std.testing.expectEqualStrings("google-cloud/gemini-2.5-flash", h.app.model.?);
}

test "ML R14: CX_MODEL=vertex/<m>, and a session that recorded vertex/<m>, start on google-cloud/<m>" {
    {
        const t = try TestUi.initExtra("", "{}", &.{}, .{ .env = &.{.{ "CX_MODEL", "vertex/x" }} });
        defer t.deinit();
        try std.testing.expectEqualStrings("google-cloud/x", t.ui.app.model.?);
    }
    const t = try TestUi.initExtra("", "{\"model\":\"fake/m\"}", &.{}, .{ .cont = true, .session_model = "vertex/x" });
    defer t.deinit();
    try expect(t.ui.conv != null);
    try std.testing.expectEqualStrings("google-cloud/x", t.ui.app.model.?);
}
```

- [ ] **Step 5: Run them to verify they fail**

Run: `zig build test -Dtest-filter="ML R14" --summary failures`
Expected: FAIL (the `canonicalRef` test passes):
- `expected "google-cloud/gemini-2.5-pro", found "vertex/gemini-2.5-pro"` (config, `/model`);
- `expected 1, found 0` (the `provider.vertex` warning);
- discover: `expected 0, found 2` on `set.notes.len` (`model "vertex/…" is not one cx knows`), its models null (`attempt to use null value`);
- `expected "google-cloud/x", found "vertex/x"` (UI load).

- [ ] **Step 6: Canonicalize in config, in discover and at `startModel`'s callers**

In `src/config/load.zig` `load`, replace

```zig
    const value = std.json.parseFromValueLeaky(types.Config, a, merged, parse_opts) catch |e| {
        setError("merged config:1:1: {t} (check field types)", .{e});
        return error.ConfigInvalid;
    };
```

with

```zig
    var value = std.json.parseFromValueLeaky(types.Config, a, merged, parse_opts) catch |e| {
        setError("merged config:1:1: {t} (check field types)", .{e});
        return error.ConfigInvalid;
    };
    // ML R14: `vertex/<m>` is `google-cloud/<m>`, and is kept so.
    if (value.model) |m| value.model = try shared.model_ref.canonicalRef(a, m);
    value.compaction.model = try shared.model_ref.canonicalRef(a, value.compaction.model);
```

In `mergeText`, replace

```zig
        .user => |home| try absoluteUserInstructions(a, &v, path, home, warnings),
    }
    try mergeValues(a, merged, v);
```

with

```zig
        .user => |home| try absoluteUserInstructions(a, &v, path, home, warnings),
    }
    try dropVertex(a, &v, path, warnings);
    try mergeValues(a, merged, v);
```

and add after `mergeText`:

```zig
/// ML R14: `vertex` names `google-cloud` in model references, so a `provider.vertex` block would
/// never be used: it is dropped from the layer, with a warning.
fn dropVertex(a: std.mem.Allocator, v: *std.json.Value, path: []const u8, warnings: *std.ArrayList([]const u8)) !void {
    const prov = v.object.getPtr("provider") orelse return;
    if (prov.* != .object or !prov.object.orderedRemove("vertex")) return;
    try warnings.append(a, try std.fmt.allocPrint(a, "{s}: provider.vertex is not read: use provider.google-cloud", .{path}));
}
```

In `src/subagent/discover.zig`, replace `Found.checkModels`

```zig
    /// R5: a model that is not `provider/model` of a provider cx knows becomes the
    /// conversation's, with a note.
    fn checkModels(f: *Found) error{OutOfMemory}!void {
        for (f.agents.items) |*x| if (x.model) |m| if (!known(f.cfg, m)) {
            try f.note("agent {s}: model \"{s}\" is not one cx knows; it uses the conversation's model", .{ x.name, defs.shown(try shared.sanitize.line(f.a, m)) });
            x.model = null;
        };
    }
```

with

```zig
    /// R5: a model that is not `provider/model` of a provider cx knows becomes the
    /// conversation's, with a note. ML R14: `vertex/<m>` is kept as `google-cloud/<m>`, from
    /// config `agent.*.model` and from front matter alike.
    fn checkModels(f: *Found) error{OutOfMemory}!void {
        for (f.agents.items) |*x| if (x.model) |m| {
            const ref = try gateway.models.canonicalRef(f.a, m);
            if (known(f.cfg, ref)) {
                x.model = ref;
                continue;
            }
            try f.note("agent {s}: model \"{s}\" is not one cx knows; it uses the conversation's model", .{ x.name, defs.shown(try shared.sanitize.line(f.a, m)) });
            x.model = null;
        };
    }
```

In `src/ui/load.zig` `Load.run`, replace

```zig
        l.model = try a.dupe(u8, subagent.startModel(&rt.agents, o.model, o.agent, recorded_agent, recorded, rt.cfg.default_agent, rt.cfg.model orelse o.env.get("CX_MODEL")) orelse "");
```

with

```zig
        const start = subagent.startModel(&rt.agents, o.model, o.agent, recorded_agent, recorded, rt.cfg.default_agent, rt.cfg.model orelse o.env.get("CX_MODEL")) orelse "";
        // ML R14: `vertex/<m>` as `google-cloud/<m>`: `--model`, `CX_MODEL`, a resumed session's.
        l.model = try a.dupe(u8, try shared.model_ref.canonicalRef(a, start));
```

In `src/cli/ask_cmd.zig` `execute`, replace

```zig
    const new_model = subagent.startModel(&rt.agents, a.model, a.agent, "", "", rt.cfg.default_agent, fallback_model);
```

with

```zig
    // ML R14: `vertex/<m>` as `google-cloud/<m>`.
    const new_model = if (subagent.startModel(&rt.agents, a.model, a.agent, "", "", rt.cfg.default_agent, fallback_model)) |m| try gateway.models.canonicalRef(agent_arena.allocator(), m) else null;
```

and replace

```zig
    const model = subagent.startModel(&rt.agents, a.model, a.agent, conv.recorded_agent, if (resumed) conv.recorded_model else "", rt.cfg.default_agent, fallback_model) orelse {
        try fail(gpa, err, no_model_text);
        return 1;
    };
```

with

```zig
    const start_model = subagent.startModel(&rt.agents, a.model, a.agent, conv.recorded_agent, if (resumed) conv.recorded_model else "", rt.cfg.default_agent, fallback_model) orelse {
        try fail(gpa, err, no_model_text);
        return 1;
    };
    // ML R14: also a resumed session's `vertex/<m>`.
    const model = try gateway.models.canonicalRef(agent_arena.allocator(), start_model);
```

(`agent_arena` is declared earlier in `execute` and freed at its end, after the turn.)

In `src/cli/workflow_cmd.zig` `execute`, replace

```zig
    // The model: --model, config, CX_MODEL.
    const model = a.model orelse rt.cfg.model orelse nonEmpty(ctx.env.get("CX_MODEL")) orelse return refuse(ar, err, ask_cmd.no_model_text);
```

with

```zig
    // The model: --model, config, CX_MODEL; ML R14: `vertex/<m>` as `google-cloud/<m>`.
    const model = try shared.model_ref.canonicalRef(ar, a.model orelse rt.cfg.model orelse nonEmpty(ctx.env.get("CX_MODEL")) orelse return refuse(ar, err, ask_cmd.no_model_text));
```

- [ ] **Step 7: Canonicalize in the UI**

In `src/ui/app.zig` `App.command`, replace

```zig
                try app.setModel(n);
```

with

```zig
                // ML R14: `vertex/<m>` is `google-cloud/<m>`; `setModel` copies it.
                try app.setModel(try gateway.models.canonicalRef(a, n));
```

and replace `App.sessionOpened`'s

```zig
        if (conv.recorded_model.len > 0) {
            const own = try app.gpa.dupe(u8, conv.recorded_model);
```

with

```zig
        if (conv.recorded_model.len > 0) {
            // ML R14: a recorded `vertex/<m>` goes on as `google-cloud/<m>`.
            var arena = std.heap.ArenaAllocator.init(app.gpa);
            defer arena.deinit();
            const own = try app.gpa.dupe(u8, try gateway.models.canonicalRef(arena.allocator(), conv.recorded_model));
```

Run: `zig build test -Dtest-filter="ML R14" --summary failures`
Expected: PASS.
Run: `zig build test -Dtest-filter="global and CX_CONFIG_CONTENT may set baseURL" --summary failures`
Expected: PASS.
Run: `zig build test -Dtest-filter="M3b R" --summary failures`
Expected: PASS (agent models other than `vertex/…` are unchanged).
Run: `zig build test -Dtest-filter="out of memory at any point of a command" --summary failures`
Expected: PASS (`sessionOpened`'s arena frees on every failure).

- [ ] **Step 8: Write the failing ACP and `cx auth` tests**

Append to `src/acp/sessions.zig`:

```zig
test "ML R14: --model vertex/<m> gives a new session google-cloud/<m>" {
    var h: Home = undefined;
    try h.init("{}", .{ .model = "vertex/gemini-2.5-pro" });
    defer h.deinit();
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const s = try h.s.create(try h.dir(arena.allocator(), "p0"));
    try T.expectEqualStrings("google-cloud/gemini-2.5-pro", s.model);
}
```

Append to `src/acp/dispatch.zig`:

```zig
test "ML R14: set_config_option takes vertex/<m> and stores google-cloud/<m>" {
    var l: Live = undefined;
    try l.initWith("{\"model\":\"fake/m\",\"provider\":{\"google-cloud\":{\"models\":[\"m\"]}}}", T.allocator);
    defer l.deinit();
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const s = try l.open();
    try l.send("{{\"jsonrpc\":\"2.0\",\"id\":3,\"method\":\"session/set_config_option\",\"params\":{{\"sessionId\":\"{s}\",\"configId\":\"model\",\"value\":\"vertex/m\"}}}}", .{s.id()});
    const got = (try l.last(a)).get("result").?.object.get("configOptions").?.array.items[1].object;
    try T.expectEqualStrings("google-cloud/m", got.get("currentValue").?.string);
    try T.expectEqualStrings("google-cloud/m", s.model);
}
```

Append to `src/cli/auth_cmd.zig`:

```zig
test "ML R14: cx auth logout vertex removes the stored google-cloud credential" {
    var h = try TestHome.init();
    defer h.deinit();
    var st = auth.Store.init(std.testing.allocator, std.testing.io, &h.env, h.home);
    try st.put("google-cloud", .{ .oauth = .{ .refresh_token = "1//secret-rt", .access_token = "ya29.secret" } });
    const r = try h.call("", &.{ "logout", "vertex" });
    defer freeResult(r);
    try std.testing.expectEqual(@as(u8, 0), r.code);
    try std.testing.expectEqualStrings("removed google-cloud\n", r.out);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expect((try st.get(arena.allocator(), "google-cloud")) == null);
}

test "ML R14: cx auth login vertex without an OAuth client prints the google-cloud text" {
    const build_options = @import("build_options");
    if (build_options.google_cloud_client_id != null) return error.SkipZigTest;
    var h = try TestHome.init();
    defer h.deinit();
    const r = try h.call("", &.{ "login", "vertex" });
    defer freeResult(r);
    try std.testing.expectEqual(@as(u8, 1), r.code);
    try std.testing.expectEqualStrings(google_client_missing, r.err);
}
```

Run: `zig build test -Dtest-filter="ML R14" --summary failures`
Expected: FAIL:
- `expected "google-cloud/gemini-2.5-pro", found "vertex/gemini-2.5-pro"` (sessions);
- dispatch: `attempt to use null value` on `.get("result").?` (the reply is the error `unknown model`);
- `expected "removed google-cloud\n", found "no credential for vertex\n"`;
- login: the API-key path is taken (`expected 1, found …` or an empty `r.err` not equal to the google-cloud text).

- [ ] **Step 9: Canonicalize in ACP and in `cx auth`**

In `src/acp/sessions.zig`, replace `Sessions.defaultModel`

```zig
    /// R4, R9: a stored session's recorded model (`""` for a new one), then `--model`, the
    /// agent's model, config `model`, `CX_MODEL`.
    fn defaultModel(x: *Sessions, rt: *runtime.Runtime, recorded: []const u8, agent: *const subagent.Agent) ?[]const u8 {
        if (recorded.len > 0) return recorded;
        if (x.o.model) |m| return m;
        if (agent.model) |m| return m;
        if (rt.cfg.model) |m| return m;
        const env = x.o.env.get("CX_MODEL") orelse return null;
        return if (env.len > 0) env else null;
    }
```

with

```zig
    /// R4, R9: a stored session's recorded model (`""` for a new one), then `--model`, the
    /// agent's model, config `model`, `CX_MODEL`. ML R14: `vertex/<m>` as `google-cloud/<m>`,
    /// in `a` (`adopt` copies it).
    fn defaultModel(x: *Sessions, a: std.mem.Allocator, rt: *runtime.Runtime, recorded: []const u8, agent: *const subagent.Agent) error{OutOfMemory}!?[]const u8 {
        const env = x.o.env.get("CX_MODEL") orelse "";
        const m = if (recorded.len > 0) recorded else x.o.model orelse agent.model orelse rt.cfg.model orelse (if (env.len > 0) env else return null);
        return try gateway.models.canonicalRef(a, m);
    }
```

In `Sessions.create`, replace

```zig
        const model = x.defaultModel(rt, "", first) orelse return x.fail(error.NoModel, "{s}", .{no_model_text});
```

with

```zig
        var arena = std.heap.ArenaAllocator.init(x.o.gpa);
        defer arena.deinit();
        const model = try x.defaultModel(arena.allocator(), rt, "", first) orelse return x.fail(error.NoModel, "{s}", .{no_model_text});
```

In `Sessions.load`, replace

```zig
        const model = x.defaultModel(rt, conv.recorded_model, agent) orelse {
            conv.close();
            return x.fail(error.NoModel, "{s}", .{no_model_text});
        };
```

with

```zig
        var arena = std.heap.ArenaAllocator.init(x.o.gpa);
        defer arena.deinit();
        const found = x.defaultModel(arena.allocator(), rt, conv.recorded_model, agent) catch |e| {
            conv.close();
            return e;
        };
        const model = found orelse {
            conv.close();
            return x.fail(error.NoModel, "{s}", .{no_model_text});
        };
```

In `src/acp/dispatch.zig` `Server.setConfig`, replace

```zig
            for (try sessions.Sessions.withCurrent(a, s.model, cat)) |m| {
                if (std.mem.eql(u8, m, p.value)) break;
            } else return x.out.failure(a, r.id_json, jsonrpc.invalid_params, "unknown model");
            try s.setModel(p.value);
```

with

```zig
            // ML R14: `vertex/<m>` is `google-cloud/<m>`, as the list names it; `setModel` copies it.
            const want = try gateway.models.canonicalRef(a, p.value);
            for (try sessions.Sessions.withCurrent(a, s.model, cat)) |m| {
                if (std.mem.eql(u8, m, want)) break;
            } else return x.out.failure(a, r.id_json, jsonrpc.invalid_params, "unknown model");
            try s.setModel(want);
```

In `src/cli/auth_cmd.zig` `dispatch`, in the `logout` branch replace

```zig
        if (args.len != 2) return usage(err);
        const provider = args[1];
        if (!try checkProvider(err, provider)) return 1;
        if (try st.remove(provider)) try out.print("removed {s}\n", .{provider}) else try out.print("no credential for {s}\n", .{provider});
```

with

```zig
        if (args.len != 2) return usage(err);
        // ML R14: `vertex` is `google-cloud`.
        const provider = shared.model_ref.canonicalProvider(args[1]);
        if (!try checkProvider(err, provider)) return 1;
        if (try st.remove(provider)) try out.print("removed {s}\n", .{provider}) else try out.print("no credential for {s}\n", .{provider});
```

and in the `login` branch replace

```zig
        if (args.len < 2) return usage(err);
        const provider = args[1];
```

with

```zig
        if (args.len < 2) return usage(err);
        // ML R14: `vertex` is `google-cloud`.
        const provider = shared.model_ref.canonicalProvider(args[1]);
```

Run: `zig build test -Dtest-filter="ML R14" --summary failures`
Expected: PASS.
Run: `zig build test -Dtest-filter="M3c R" --summary failures`
Expected: PASS (ACP's create, load and model choice are unchanged for other refs; R9's sweep counts too).
Run: `zig build test -Dtest-filter="login" --summary failures`
Expected: PASS.

- [ ] **Step 10: The docs**

Append to `src/cli/help.zig`:

```zig
test "ML R14: docs/providers.md names vertex as google-cloud and ends it as a custom provider" {
    const gpa = std.testing.allocator;
    const doc = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, "docs/providers.md", gpa, .limited(1 << 20));
    defer gpa.free(doc);
    try std.testing.expect(std.mem.indexOf(u8, doc, "`vertex` is another name for `google-cloud`") != null);
    try std.testing.expect(std.mem.indexOf(u8, doc, "so `vertex` can no longer name a custom provider") != null);
}
```

Run: `zig build test -Dtest-filter="ML R14: docs" --summary failures`
Expected: FAIL (`expected true`, the sentence is not there).

In `docs/providers.md`, after the paragraph that starts "To `google` and `google-cloud`, cx sends the schemas of its own tools", add:

```markdown
`vertex` is another name for `google-cloud`. `vertex/gemini-2.5-pro` works wherever a model is named: config `model` and `compaction.model`, `--model`, `CX_MODEL`, `/model`, an agent's `model`, and the editor's model option. cx stores and shows it as `google-cloud/gemini-2.5-pro`, also for a session that recorded `vertex/…`. `cx auth login vertex` and `cx auth logout vertex` act on `google-cloud`. Config keys stay `provider.google-cloud`: a `provider.vertex` block is not read, and cx warns about it, so `vertex` can no longer name a custom provider. The `google` provider is the Gemini API with an API key; its missing-key message points at `google-cloud/<model>` for Gemini on Vertex AI.
```

Run: `zig build test -Dtest-filter="ML R14: docs" --summary failures`
Expected: PASS.
Run: `wc -l src/config/load.zig src/acp/dispatch.zig src/acp/sessions.zig src/ui/app.zig src/ui/commands.zig src/cli/auth_cmd.zig src/subagent/discover.zig`
Expected: each under 1,500 (`load.zig` about 1,262, `dispatch.zig` about 1,070, `app.zig` about 1,330 after Task 2).

- [ ] **Step 11: Run `task ci` and commit**

Run: `timeout 2400 task ci`
Expected: exit 0 (the boundary check passes: `src/config` reaches `canonicalRef` through `src/shared/shared.zig`, and every other caller through `src/gateway/gateway.zig` or `shared`).

```bash
git add src/shared/model_ref.zig src/shared/shared.zig src/gateway/models.zig src/auth/credentials.zig src/config/load.zig src/subagent/discover.zig src/ui/load.zig src/cli/ask_cmd.zig src/cli/workflow_cmd.zig src/acp/sessions.zig src/acp/dispatch.zig src/ui/app.zig src/ui/test_ui.zig src/ui/commands.zig src/cli/auth_cmd.zig src/cli/help.zig docs/providers.md
git commit -m "fix(providers): a google-cloud hint in the google API-key error; vertex is another name for google-cloud (ML R13, R14)

Claude-Session: https://claude.ai/code/session_013kg9L3isTJdk8x68gw6yuv"
```

---
### Task 4: A total, capped parser for Copilot's `/models` reply

**Implements:** R9

**Files:**
- Create: `src/gateway/copilot_models.zig` — `Entry`, `max_models`, `max_id_bytes`, `parse`, `validId`, the ML R9 tests and `test "fuzz: copilot_models (ML R9)"`
- Create: `tests/fuzz/corpus/copilot_models/seed-1.bin` — a well-formed reply, as std.testing.Smith reads a first `slice`
- Modify: `src/gateway/gateway.zig` — the `pub const` list (after `pub const secrets = @import("secrets.zig");`) and the `test` block (after `_ = @import("secrets.zig");`)
- Modify: `src/fuzz_targets.zig` — the `test` block (after `_ = @import("gateway/fake.zig");`)
- Modify: `tests/fuzz/targets.json` — one entry after `worktree_gitdir`
- Test: `src/gateway/copilot_models.zig`

**Interfaces:**
- Consumes:
  - `std.json.parseFromSliceLeaky(comptime T: type, allocator: Allocator, s: []const u8, options: ParseOptions) ParseError(Scanner)!T` with `T = std.json.Value` and `.allocate = .alloc_always` (as `parseDevice` in `src/auth/github_device.zig`); `std.json.Value` tags `.object` (`ObjectMap`, `.get(name) ?Value`), `.array` (`.items`), `.string`, `.integer` (i64), `.bool`, `.float`, `.number_string`, `.null`.
  - `@import("fuzz_seed").slices(comptime seeds: anytype) [seeds.len][]const u8` (`src/fuzz_seed.zig`), `@import("fuzz_corpus").<name>.*` (generated by `build.zig` from `tests/fuzz/targets.json` and `tests/fuzz/corpus/<name>/`), `std.testing.fuzz({}, Probe.run, .{ .corpus = … })`, `smith.slice(&buf) usize` (as in `src/gateway/recovery.zig` `test "fuzz: error_body_classify"`).
- Produces:
  - `gateway.copilot_models.Entry = struct { id: []const u8, context_window: ?u64 }`
  - `gateway.copilot_models.max_models = 512`, `gateway.copilot_models.max_id_bytes = 128`
  - `gateway.copilot_models.parse(a: std.mem.Allocator, bytes: []const u8) error{OutOfMemory}![]const Entry` — the kept models in reply order, each id once (the first wins), at most 512. Everything, the parse tree too, is allocated in `a`: callers pass a scratch arena and copy what they keep (Task 5 does).
  - `gateway.copilot_models.validId(id: []const u8) bool`
  - fuzz target `copilot_models`.

- [ ] **Step 1: Write the failing tests**

Create `src/gateway/copilot_models.zig` with only its header, imports and tests:

```zig
//! ML R9: reads the reply of Copilot's `GET /models`: the models the account may use in chat.
//! Total: any bytes give a list, at worst an empty one, never a crash. The endpoint is not
//! documented; its field names (`data`, `id`, `capabilities.type`,
//! `capabilities.limits.max_context_window_tokens`, `model_picker_enabled`, `policy.state`) are
//! taken from how other open-source clients read it, so every field but `id` is optional.
const std = @import("std");

const T = std.testing;

/// The ids of `parse(a, bytes)`, joined by spaces.
fn ids(a: std.mem.Allocator, bytes: []const u8) ![]const u8 {
    const list = try parse(a, bytes);
    var out: std.ArrayList(u8) = .empty;
    for (list, 0..) |e, i| {
        if (i > 0) try out.append(a, ' ');
        try out.appendSlice(a, e.id);
    }
    return out.items;
}

test "ML R9: a well-formed reply gives its chat models in order, with their context windows" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const list = try parse(arena.allocator(),
        \\{"data":[
        \\ {"id":"gpt-4.1","name":"GPT-4.1","capabilities":{"type":"chat","limits":{"max_context_window_tokens":128000,"max_output_tokens":16384}},"model_picker_enabled":true,"policy":{"state":"enabled"}},
        \\ {"id":"text-embedding-3-small","capabilities":{"type":"embeddings"}},
        \\ {"id":"claude-sonnet-4.6","capabilities":{"type":"chat"}}
        \\],"object":"list"}
    );
    try T.expectEqual(@as(usize, 2), list.len);
    try T.expectEqualStrings("gpt-4.1", list[0].id);
    try T.expectEqual(@as(?u64, 128000), list[0].context_window);
    try T.expectEqualStrings("claude-sonnet-4.6", list[1].id);
    try T.expectEqual(@as(?u64, null), list[1].context_window);
}

test "ML R9: each rule drops a model; a field that is absent keeps it" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][2][]const u8{
        .{ "{\"data\":[{\"id\":\"m\"}]}", "m" },
        .{ "{\"data\":[{\"id\":\"m\",\"capabilities\":{}}]}", "m" },
        .{ "{\"data\":[{\"id\":\"m\",\"capabilities\":{\"type\":\"chat\"}}]}", "m" },
        .{ "{\"data\":[{\"id\":\"m\",\"capabilities\":{\"type\":\"completion\"}}]}", "" },
        .{ "{\"data\":[{\"id\":\"m\",\"capabilities\":{\"type\":1}}]}", "" },
        .{ "{\"data\":[{\"id\":\"m\",\"model_picker_enabled\":false}]}", "" },
        .{ "{\"data\":[{\"id\":\"m\",\"model_picker_enabled\":true}]}", "m" },
        .{ "{\"data\":[{\"id\":\"m\",\"model_picker_enabled\":null}]}", "m" },
        .{ "{\"data\":[{\"id\":\"m\",\"policy\":{\"state\":\"disabled\"}}]}", "" },
        .{ "{\"data\":[{\"id\":\"m\",\"policy\":{\"state\":\"unconfigured\"}}]}", "" },
        .{ "{\"data\":[{\"id\":\"m\",\"policy\":{\"state\":\"enabled\"}}]}", "m" },
        .{ "{\"data\":[{\"id\":\"m\",\"policy\":{}}]}", "m" },
    }) |c| try T.expectEqualStrings(c[1], try ids(a, c[0]));
}

test "ML R9: only a positive integer is a context window" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "0", "-5", "1.5", "\"128000\"", "null", "true", "99999999999999999999" }) |v| {
        const json = try std.fmt.allocPrint(a, "{{\"data\":[{{\"id\":\"m\",\"capabilities\":{{\"limits\":{{\"max_context_window_tokens\":{s}}}}}}}]}}", .{v});
        const list = try parse(a, json);
        try T.expectEqual(@as(usize, 1), list.len);
        try T.expectEqual(@as(?u64, null), list[0].context_window);
    }
}

test "ML R9: an id is 1 to 128 bytes of A-Z a-z 0-9 . _ -" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const long = "a" ** 128;
    for ([_][2][]const u8{
        .{ "{\"data\":[{\"id\":\"\"}]}", "" },
        .{ "{\"data\":[{\"id\":\"" ++ long ++ "\"}]}", long },
        .{ "{\"data\":[{\"id\":\"" ++ long ++ "a\"}]}", "" },
        .{ "{\"data\":[{\"id\":\"a/b\"},{\"id\":\"a b\"},{\"id\":\"caf\\u00e9\"},{\"id\":\"x\\n\"},{\"id\":5},{\"name\":\"no id\"}]}", "" },
        .{ "{\"data\":[{\"id\":\"Gpt_4.1-x\"}]}", "Gpt_4.1-x" },
    }) |c| try T.expectEqualStrings(c[1], try ids(a, c[0]));
}

test "ML R9: at most 512 models, each id once" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var json: std.ArrayList(u8) = .empty;
    try json.appendSlice(a, "{\"data\":[{\"id\":\"m0\"}");
    // `m0` again is dropped, so the kept ones are m0 … m511.
    for (0..600) |i| try json.print(a, ",{{\"id\":\"m{d}\"}}", .{i});
    try json.appendSlice(a, "]}");
    const list = try parse(a, json.items);
    try T.expectEqual(@as(usize, max_models), list.len);
    try T.expectEqualStrings("m0", list[0].id);
    try T.expectEqualStrings("m1", list[1].id);
    try T.expectEqualStrings("m511", list[511].id);
}

test "ML R9: any other shape gives an empty list" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "", "{", "[]", "42", "\"x\"", "null", "{}", "{\"data\":{}}", "{\"data\":\"x\"}", "{\"data\":[1,\"x\",null,[]]}", "<html>forbidden</html>" }) |bytes| {
        try T.expectEqual(@as(usize, 0), (try parse(a, bytes)).len);
    }
}
```

In `src/gateway/gateway.zig`, after `pub const secrets = @import("secrets.zig");` add:

```zig
/// ML R9: the reply of Copilot's `GET /models`.
pub const copilot_models = @import("copilot_models.zig");
```

and in its `test` block, after `_ = @import("secrets.zig");`, add:

```zig
    _ = @import("copilot_models.zig");
```

- [ ] **Step 2: Run them to verify they fail**

Run: `zig build test -Dtest-filter="ML R9" --summary failures`
Expected: FAIL to compile: `error: use of undeclared identifier 'parse'` (and `'max_models'`) in `src/gateway/copilot_models.zig`.

- [ ] **Step 3: Write the parser**

In `src/gateway/copilot_models.zig`, between `const std = @import("std");` and `const T = std.testing;`, add:

```zig
/// R9: the most models kept, and the longest id.
pub const max_models = 512;
pub const max_id_bytes = 128;

pub const Entry = struct {
    id: []const u8,
    /// `capabilities.limits.max_context_window_tokens`, when it is a positive integer.
    context_window: ?u64,
};

/// R9: the kept models, in the reply's order, each id once (the first wins), at most
/// `max_models`. A model is kept when its `id` is valid (`validId`), `capabilities.type` is
/// `chat` when present, `model_picker_enabled` is not `false` when present, and `policy.state`
/// is `enabled` when present. Anything that is not an object with a `data` array gives an empty
/// list. Everything, the parse tree too, is allocated in `a`: pass a scratch arena and copy what
/// you keep.
pub fn parse(a: std.mem.Allocator, bytes: []const u8) error{OutOfMemory}![]const Entry {
    const root = std.json.parseFromSliceLeaky(std.json.Value, a, bytes, .{ .allocate = .alloc_always }) catch |e| {
        if (e == error.OutOfMemory) return error.OutOfMemory;
        return &.{};
    };
    const data = field(root, "data") orelse return &.{};
    if (data != .array) return &.{};
    var out: std.ArrayList(Entry) = .empty;
    for (data.array.items) |m| {
        if (out.items.len == max_models) break;
        const e = entry(m) orelse continue;
        if (has(out.items, e.id)) continue;
        try out.append(a, e);
    }
    return out.items;
}

/// R9: 1 to `max_id_bytes` bytes of `A-Z a-z 0-9 . _ -`.
pub fn validId(id: []const u8) bool {
    if (id.len == 0 or id.len > max_id_bytes) return false;
    for (id) |c| switch (c) {
        'A'...'Z', 'a'...'z', '0'...'9', '.', '_', '-' => {},
        else => return false,
    };
    return true;
}

/// `v.name` when `v` is an object that has it.
fn field(v: std.json.Value, name: []const u8) ?std.json.Value {
    if (v != .object) return null;
    return v.object.get(name);
}

fn entry(m: std.json.Value) ?Entry {
    const id = field(m, "id") orelse return null;
    if (id != .string or !validId(id.string)) return null;
    const caps = field(m, "capabilities");
    if (caps) |c| if (field(c, "type")) |t| {
        if (t != .string or !std.mem.eql(u8, t.string, "chat")) return null;
    };
    if (field(m, "model_picker_enabled")) |p| if (p == .bool and !p.bool) return null;
    if (field(m, "policy")) |pol| if (field(pol, "state")) |s| {
        if (s != .string or !std.mem.eql(u8, s.string, "enabled")) return null;
    };
    var context: ?u64 = null;
    if (caps) |c| if (field(c, "limits")) |l| if (field(l, "max_context_window_tokens")) |n| {
        if (n == .integer and n.integer > 0) context = @intCast(n.integer);
    };
    return .{ .id = id.string, .context_window = context };
}

fn has(list: []const Entry, id: []const u8) bool {
    for (list) |e| if (std.mem.eql(u8, e.id, id)) return true;
    return false;
}
```

- [ ] **Step 4: Run the tests to verify they pass**

Run: `zig build test -Dtest-filter="ML R9" --summary failures`
Expected: PASS (6 tests).

- [ ] **Step 5: Register the fuzz target with a seed corpus**

Write the seed (a little-endian u32 length, then the bytes, as `src/fuzz_seed.zig` encodes them):

```bash
python3 - <<'PY'
import pathlib, struct
body = b'{"data":[{"id":"gpt-4.1","capabilities":{"type":"chat","limits":{"max_context_window_tokens":128000}},"model_picker_enabled":true,"policy":{"state":"enabled"}},{"id":"text-embedding-3-small","capabilities":{"type":"embeddings"}},{"id":"claude-sonnet-4.6","policy":{"state":"disabled"}}],"object":"list"}'
d = pathlib.Path("tests/fuzz/corpus/copilot_models")
d.mkdir(parents=True, exist_ok=True)
(d / "seed-1.bin").write_bytes(struct.pack("<I", len(body)) + body)
PY
```

In `tests/fuzz/targets.json`, replace the last entry line

```json
  {"name": "worktree_gitdir", "module": "cx", "test": "fuzz: worktree_gitdir", "iterations": 200000}
```

with

```json
  {"name": "worktree_gitdir", "module": "cx", "test": "fuzz: worktree_gitdir", "iterations": 200000},
  {"name": "copilot_models", "module": "cx", "test": "fuzz: copilot_models (ML R9)", "iterations": 200000}
```

In `src/fuzz_targets.zig`, after `_ = @import("gateway/fake.zig");` add:

```zig
    _ = @import("gateway/copilot_models.zig");
```

Append to `src/gateway/copilot_models.zig`:

```zig
test "fuzz: copilot_models (ML R9)" {
    const Probe = struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            var buf: [4096]u8 = undefined;
            const n = smith.slice(&buf);
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            const list = try parse(arena.allocator(), buf[0..n]);
            try std.testing.expect(list.len <= max_models);
            for (list, 0..) |e, i| {
                try std.testing.expect(validId(e.id));
                if (e.context_window) |c| try std.testing.expect(c > 0);
                for (list[0..i]) |prev| try std.testing.expect(!std.mem.eql(u8, prev.id, e.id));
            }
        }
    };
    try std.testing.fuzz({}, Probe.run, .{ .corpus = &(@import("fuzz_seed").slices(.{
        "{\"data\":[{\"id\":\"gpt-4.1\"},{\"id\":\"gpt-4.1\"}]}",
        "{\"data\":[{\"id\":\"\"},{\"id\":\"a b\"},{\"id\":\"m\",\"capabilities\":{\"limits\":{\"max_context_window_tokens\":-1}}}]}",
    }) ++ @import("fuzz_corpus").copilot_models.*) });
}
```

- [ ] **Step 6: Check the registry and replay the seeds**

Run: `python3 scripts/check-fuzz-registry.py .`
Expected: exit 0, no output.
Run: `zig build fuzz -Dfuzz-target=copilot_models`
Expected: exit 0.
Run: `zig build test -Dtest-filter="copilot_models" --summary failures`
Expected: PASS (`fuzz: copilot_models (ML R9)` replays its seeds as a unit test).

- [ ] **Step 7: Run the whole check**

Run: `timeout 2400 task ci`
Expected: exit 0.

- [ ] **Step 8: Commit**

```bash
git add src/gateway/copilot_models.zig src/gateway/gateway.zig src/fuzz_targets.zig tests/fuzz/targets.json tests/fuzz/corpus/copilot_models/seed-1.bin
git commit -m "feat(gateway): a total, capped parser for Copilot's model list, with a fuzz target (ML R9)

Claude-Session: https://claude.ai/code/session_013kg9L3isTJdk8x68gw6yuv"
```

---

### Task 5: The background Copilot request, owned by the runtime

**Implements:** R8, R11 (the reasons), R12

**Files:**
- Create: `src/runtime/copilot_list.zig` — `CopilotList` (state, both tasks, `start`, `view`, `stopBegin`, `stopEnd`, `deinit`), `View`, `FetchFn`, and the test helpers `TestServer`, `response`, `test_auth_json`, `test_reply_body`
- Create: `src/runtime/copilot_list_test.zig` — the runtime tests (ML R8, R11, R12)
- Modify: `src/runtime/runtime.zig` — exports (after Task 1's `pub const model_list = @import("model_list.zig");`), `Runtime` fields (after `secrets_list`), `initWith` (`rt.* = .{ … }`), new `startCopilotList` and `copilotList`, `shutdownServers`, `leaked`, `deinit`, and the test block with `_ = @import("conversation.zig");`
- Test: `src/runtime/copilot_list_test.zig`

**Interfaces:**
- Consumes:
  - Task 4: `gateway.copilot_models.Entry`, `gateway.copilot_models.parse(a, bytes) error{OutOfMemory}![]const Entry`.
  - `gateway.secrets.hasCredential(gw: *Gateway, model_ref: []const u8) error{ Canceled, OutOfMemory }!bool` (`src/gateway/secrets.zig`).
  - `gateway.providers.resolve(id: []const u8, model: []const u8, cfg: ?config.ProviderConfig) !Provider`, `gateway.providers.fixedHeaders(p: Provider, last: ?chat.Role, buf: *[6]net.Header) []const net.Header` (`src/gateway/providers.zig`); for `copilot` + `gpt-4.1` they give `openai-intent: conversation-edits`, `x-github-api-version: 2026-06-01`, `x-initiator: user` and no `anthropic-version`.
  - `Gateway` fields `io`, `cfg: *const config.Config` (`cfg.provider.map.get("copilot")`), `net: *net.Client`, `creds: *auth.credentials.Credentials` (`src/gateway/stream.zig`).
  - `Credentials.headers(self, arena: std.mem.Allocator, provider_id: []const u8, style: HeaderStyle, auth: AuthKind, now_ms: i64) ![]const net.Header` with `.bearer`, `.oauth_token` (`src/auth/credentials.zig`; a Copilot token is read from the store, `authorization: Bearer <access_token>`).
  - `shared.net.Client.fetchAll(self, gpa, method: std.http.Method, url, headers: []const Header, body: ?[]const u8, limit: usize) !Fetched`, `shared.net.Fetched = struct { status: u16, body: []u8 }` (body freed with `gpa`; over `limit` bytes: `error.StreamTooLong`), `shared.net.Header`.
  - `shared.net.Loopback` (`listen(io)`, `port()`, `acceptRequest(gpa, io, limit) !Request`, `respondRaw(io, bytes)`, `deinit(io)`), `shared.net.Request` (`method`, `target`, `head`, `deinit(gpa)`).
  - `shared.secret.Wiping` (`.init(child)`, `.allocator()`).
  - `mcp.manager.Wake = struct { ctx: *anyopaque, f: *const fn (ctx: *anyopaque) void }` (`src/mcp/manager.zig`).
  - std: `io.concurrent(function, args) ConcurrentError!Future(R)`, `Future(void).cancel(io)` / `.await(io)` (idempotent, not thread-safe), `std.Io.Event` (`.unset`, `set(io)`, `isSet()`, `wait(io) Cancelable!void`, `waitUncancelable(io)`, `waitTimeout(io, Timeout) (error{Timeout} || Cancelable)!void`), `std.Io.Mutex` (`.init`, `lockUncancelable(io)`, `unlock(io)`), `io.swapCancelProtection(.blocked)`, `io.recancel()`, `std.atomic.Value(bool)`.
- Produces:
  - `runtime.copilot_list` (the file), with `CopilotList`, `View = union(enum) { none, pending, ready: []const Entry, failed: []const u8 }`, `FetchFn = *const fn (client: *net.Client, gpa: std.mem.Allocator, url: []const u8, headers: []const net.Header, limit: usize) anyerror!net.Fetched`, `default_deadline_ms: u32 = 10_000`, `default_stop_wait_ms: u32 = 250`, `max_reply_bytes = 1 << 20`.
  - `runtime.CopilotView = copilot_list.View`.
  - `Runtime.copilot: copilot_list.CopilotList` with test-settable `deadline_ms: u32`, `stop_wait_ms: u32`, `fetch_fn: FetchFn` (set before `startCopilotList`, except `stop_wait_ms`, read by `shutdownServers`).
  - `Runtime.startCopilotList(self: *Runtime, wake: ?mcp.manager.Wake) void` — no I/O; at most one attempt per runtime.
  - `Runtime.copilotList(self: *Runtime) CopilotView` — under the list's mutex; `ready` slices and `failed` reasons stay valid until `Runtime.deinit`.
  - `Runtime.leaked()` also true when the Copilot task was left (R12).
  - Test helpers: `copilot_list.TestServer.start(gpa, io, reply: ?[]const u8, gated: bool) !*TestServer`, `.open()`, `.config(a) ![]const u8` (`{"model":"fake/m","provider":{"copilot":{"baseURL":"http://127.0.0.1:<port>"}}}`), `.requests: std.atomic.Value(u32)`, `.first: ?[]u8` (`"<METHOD> <target>\n"` and the header lines), `.deinit()`; `copilot_list.response(a, status_line, body) ![]const u8`; `copilot_list.test_auth_json` (a `home/auth.json` with a Copilot token `copilot-access-fake-ml`); `copilot_list.test_reply_body` (gives `gpt-4.1` with 64,000 context and `o9-copilot-only` without one).

- [ ] **Step 1: Write the failing runtime tests**

Create `src/runtime/copilot_list_test.zig`:

```zig
//! ML R8, R11, R12: Copilot's model list against a loopback stand-in for Copilot's base URL
//! (`provider.copilot.baseURL` in `CX_CONFIG_CONTENT`, which user config may set). No test
//! reaches GitHub, the Keychain or `~/.cx`.
const std = @import("std");
const shared = @import("../shared/shared.zig");
const runtime = @import("runtime.zig");
const copilot_list = @import("copilot_list.zig");
const TestServer = copilot_list.TestServer;
const T = std.testing;

/// A runtime in a temp project, signed in to Copilot (a plain `auth.json`) or not.
const Rig = struct {
    tmp: std.testing.TmpDir,
    env: std.process.Environ.Map,
    rt: *runtime.Runtime = undefined,

    fn init(config: []const u8, signed_in: bool) !*Rig {
        const gpa = T.allocator;
        const io = T.io;
        const r = try gpa.create(Rig);
        errdefer gpa.destroy(r);
        r.* = .{ .tmp = std.testing.tmpDir(.{}), .env = .init(gpa) };
        errdefer {
            r.env.deinit();
            r.tmp.cleanup();
        }
        try r.tmp.dir.createDirPath(io, "repo/.git");
        try r.tmp.dir.createDirPath(io, "home");
        if (signed_in) try r.tmp.dir.writeFile(io, .{ .sub_path = "home/auth.json", .data = copilot_list.test_auth_json });
        const base = try r.tmp.dir.realPathFileAlloc(io, ".", gpa);
        defer gpa.free(base);
        var buf: [4096]u8 = undefined;
        try r.env.put("HOME", base);
        try r.env.put("CX_HOME", try std.fmt.bufPrint(&buf, "{s}/home", .{base}));
        try r.env.put("CX_NO_KEYCHAIN", "1");
        try r.env.put("CX_CONFIG_CONTENT", config);
        var warn_buf: [2048]u8 = undefined;
        var warn: std.Io.Writer = .fixed(&warn_buf);
        r.rt = try runtime.Runtime.initWith(gpa, io, &r.env, try std.fmt.bufPrint(&buf, "{s}/repo", .{base}), &warn);
        return r;
    }

    fn deinit(r: *Rig) void {
        r.rt.deinit();
        r.env.deinit();
        r.tmp.cleanup();
        T.allocator.destroy(r);
    }
};

fn nowMs() i64 {
    return std.Io.Timestamp.now(T.io, .awake).toMilliseconds();
}

/// The list once it is no longer `pending`.
fn settle(rt: *runtime.Runtime, ms: i64) !runtime.CopilotView {
    const until = nowMs() + ms;
    while (true) {
        const v = rt.copilotList();
        if (v != .pending) return v;
        if (nowMs() >= until) return error.StillPending;
        try T.io.sleep(.fromMilliseconds(5), .awake);
    }
}

fn untilRequests(s: *TestServer, n: u32, ms: i64) !void {
    const until = nowMs() + ms;
    while (s.requests.load(.acquire) < n) {
        if (nowMs() >= until) return error.NoRequest;
        try T.io.sleep(.fromMilliseconds(5), .awake);
    }
}

fn countWake(ctx: *anyopaque) void {
    const n: *std.atomic.Value(u32) = @ptrCast(@alignCast(ctx));
    _ = n.fetchAdd(1, .acq_rel);
}

test "ML R8, R9: one GET /models with the bearer and Copilot's headers, once per runtime; its models are kept" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const server = try TestServer.start(T.allocator, T.io, try copilot_list.response(a, "200 OK", copilot_list.test_reply_body), false);
    defer server.deinit();
    const r = try Rig.init(try server.config(a), true);
    defer r.deinit();
    try T.expect(r.rt.copilotList() == .none);
    var wakes: std.atomic.Value(u32) = .init(0);
    r.rt.startCopilotList(.{ .ctx = &wakes, .f = countWake });
    r.rt.startCopilotList(null); // at most one attempt per runtime
    const v = try settle(r.rt, 5000);
    try T.expect(v == .ready);
    try T.expectEqual(@as(usize, 2), v.ready.len);
    try T.expectEqualStrings("gpt-4.1", v.ready[0].id);
    try T.expectEqual(@as(?u64, 64_000), v.ready[0].context_window);
    try T.expectEqualStrings("o9-copilot-only", v.ready[1].id);
    try T.expectEqual(@as(?u64, null), v.ready[1].context_window);
    try T.expectEqual(@as(u32, 1), server.requests.load(.acquire));
    const head = server.first.?;
    try T.expect(std.mem.startsWith(u8, head, "GET /models\n"));
    for ([_][]const u8{ "authorization: Bearer copilot-access-fake-ml\n", "x-github-api-version: 2026-06-01\n", "openai-intent: conversation-edits\n", "x-initiator: user\n" }) |h| {
        if (std.mem.indexOf(u8, head, h) == null) {
            std.debug.print("no \"{s}\" in:\n{s}", .{ h, head });
            return error.HeaderMissing;
        }
    }
    try T.expect(std.mem.indexOf(u8, head, "anthropic-version") == null);
    // The wake ran under the same lock that published the list.
    try T.expect(wakes.load(.acquire) >= 1);
    try T.expect(!r.rt.leaked());
}

test "ML R8: without a Copilot credential no request is sent and nothing is reported" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const server = try TestServer.start(T.allocator, T.io, try copilot_list.response(a, "200 OK", copilot_list.test_reply_body), false);
    defer server.deinit();
    const r = try Rig.init(try server.config(a), false);
    defer r.deinit();
    r.rt.startCopilotList(null);
    try T.expect((try settle(r.rt, 5000)) == .none);
    try T.expectEqual(@as(u32, 0), server.requests.load(.acquire));
}

test "ML R8, R11: a reply over 1 MiB is not read: reply too large" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const big = try a.alloc(u8, copilot_list.max_reply_bytes + 1);
    @memset(big, ' ');
    const server = try TestServer.start(T.allocator, T.io, try copilot_list.response(a, "200 OK", big), false);
    defer server.deinit();
    const r = try Rig.init(try server.config(a), true);
    defer r.deinit();
    r.rt.startCopilotList(null);
    const v = try settle(r.rt, 5000);
    try T.expect(v == .failed);
    try T.expectEqualStrings("reply too large", v.failed);
}

test "ML R11: a failure names the HTTP status, an empty or unreadable list, or the deadline" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Case = struct { reply: ?[]const u8, deadline_ms: u32, reason: []const u8 };
    const cases = [_]Case{
        .{ .reply = try copilot_list.response(a, "403 Forbidden", "{\"message\":\"not for this account\"}"), .deadline_ms = copilot_list.default_deadline_ms, .reason = "HTTP 403" },
        .{ .reply = try copilot_list.response(a, "200 OK", "{\"data\":[]}"), .deadline_ms = copilot_list.default_deadline_ms, .reason = "no models" },
        .{ .reply = try copilot_list.response(a, "200 OK", "<html>maintenance</html>"), .deadline_ms = copilot_list.default_deadline_ms, .reason = "no models" },
        // Never answered: the outer task's deadline.
        .{ .reply = null, .deadline_ms = 100, .reason = "timed out" },
    };
    for (cases) |c| {
        const server = try TestServer.start(T.allocator, T.io, c.reply, false);
        defer server.deinit();
        const r = try Rig.init(try server.config(a), true);
        defer r.deinit();
        r.rt.copilot.deadline_ms = c.deadline_ms;
        r.rt.startCopilotList(null);
        const v = try settle(r.rt, 5000);
        try T.expect(v == .failed);
        try T.expectEqualStrings(c.reason, v.failed);
    }
}

test "ML R12: shutdownServers ends a request that waits for its reply, within the bound, with no leak and no failure" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const server = try TestServer.start(T.allocator, T.io, null, false);
    defer server.deinit();
    const r = try Rig.init(try server.config(a), true);
    defer r.deinit();
    r.rt.startCopilotList(null);
    try untilRequests(server, 1, 5000);
    const t0 = nowMs();
    r.rt.shutdownServers();
    // 250 ms is the bound; the rest is room for a loaded machine.
    try T.expect(nowMs() - t0 < 750);
    try T.expect(!r.rt.leaked());
    // Cancellation is never reported as a failure.
    try T.expect(r.rt.copilotList() == .none);
    // `r.deinit` frees everything under the testing allocator.
}

var stuck_entered: std.Io.Event = .unset;
var stuck_release: std.Io.Event = .unset;

/// Like a name lookup that cannot be interrupted: ignores cancel until the test releases it.
fn stuckFetch(_: *shared.net.Client, _: std.mem.Allocator, _: []const u8, _: []const shared.net.Header, _: usize) anyerror!shared.net.Fetched {
    const io = T.io;
    const was = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(was);
    stuck_entered.set(io);
    stuck_release.waitUncancelable(io);
    return error.Late;
}

test "ML R12: a request that ignores cancel is left behind: shutdownServers returns within 250 ms and leaked() is true" {
    stuck_entered = .unset;
    stuck_release = .unset;
    const r = try Rig.init("{\"model\":\"fake/m\"}", true);
    defer r.deinit();
    // Runs before `r.deinit` (defers run in reverse): a failed check must not leave `deinit`
    // waiting for the stuck fetch.
    defer stuck_release.set(T.io);
    r.rt.copilot.fetch_fn = stuckFetch;
    r.rt.startCopilotList(null);
    try stuck_entered.wait(T.io);
    const t0 = nowMs();
    r.rt.shutdownServers();
    try T.expect(nowMs() - t0 < 250 + 350);
    try T.expect(r.rt.leaked());
    // A front end would end the process here. The deferred `stuck_release.set` lets the fetch
    // end first, so that `deinit`, which waits for both tasks with no bound, returns.
}
```

In `src/runtime/runtime.zig`, in the test block that has `_ = @import("conversation.zig");`, add after `_ = @import("tool_schemas_test.zig");` (and after Task 1's `_ = @import("model_list.zig");`):

```zig
    _ = @import("copilot_list.zig");
    _ = @import("copilot_list_test.zig");
```

- [ ] **Step 2: Run them to verify they fail**

Run: `zig build test -Dtest-filter="ML R" --summary failures`
Expected: FAIL to compile: `unable to load '…/src/runtime/copilot_list.zig': FileNotFound`.

- [ ] **Step 3: Write the list**

Create `src/runtime/copilot_list.zig`:

```zig
//! ML R8–R12: Copilot's own model list. Once per runtime, after the first paint (the terminal
//! UI) or once a project's runtime has started (`cx acp`), a background task asks GitHub which
//! models the account can use: `GET <copilot base URL>/models`. Nothing waits for it.
//!
//! Two tasks:
//! - the outer task checks the Copilot credential (on macOS it may run `security`), starts the
//!   inner task, polls it against `deadline_ms`, publishes the result and calls the wake;
//! - the inner task builds the headers in wiped memory, sends the request and parses the reply.
//!
//! Who owns what:
//! - `mutex` guards `state` and `wake`, nothing else. A leaf lock: only `Wake.f` runs under it,
//!   which writes a byte to a pipe and takes no lock.
//! - `started`, `outer`, `gw`: the caller's thread (`start`, `stopEnd`, `deinit`). ACP calls them
//!   from its reader task, the UI from its loop. `std.Io.Future` is not thread-safe.
//! - `inner`: the outer task only. The outer task never returns before the inner one has ended,
//!   so cancelling and awaiting `outer` (in `deinit`) waits for both.
//! - `got`, `reason_buf`: written by the inner task before it sets `inner_done`, read by the
//!   outer task after.
//! - `arena`: the entries of a `ready` list, written by the inner task, never changed once
//!   published, freed by `deinit` after both tasks ended. Readers keep the slices until then.
//! - `stop`, `leaks`: atomics; `done`, `inner_done`: events. No lock.
//!
//! Shutdown (R12): `stopBegin` clears the wake and sets `stop`; the outer task sees it within
//! `poll_ms` and cancels the inner one. `stopEnd` waits for `done` until the shutdown's deadline
//! and sets `leaks` when it has not come (a name lookup cannot always be interrupted); front ends
//! then end the process instead of calling `deinit`. `deinit` cancels the outer task and waits
//! for it with no bound.
const std = @import("std");
const shared = @import("../shared/shared.zig");
const gateway = @import("../gateway/gateway.zig");
const mcp = @import("../mcp/mcp.zig");
const net = shared.net;

pub const Entry = gateway.copilot_models.Entry;

/// R11: how long the request may take, measured by the outer task.
pub const default_deadline_ms: u32 = 10_000;
/// R12: how long `shutdownServers` waits for the tasks.
pub const default_stop_wait_ms: u32 = 250;
/// R9: the most of a reply that is read.
pub const max_reply_bytes: usize = 1 << 20;
const poll_ms: u32 = 20;
/// The headers are those of a Chat Completions request (no `anthropic-version`): R8.
const header_model = "gpt-4.1";
const check_ref = "copilot/" ++ header_model;

/// `net.Client.fetchAll` for a GET without a body; tests put in one that ignores cancel.
pub const FetchFn = *const fn (client: *net.Client, gpa: std.mem.Allocator, url: []const u8, headers: []const net.Header, limit: usize) anyerror!net.Fetched;

/// What the attempt has come to.
pub const View = union(enum) {
    /// Not started; or ended with no request (no Copilot credential) or stopped: nothing to say.
    none,
    /// The attempt runs.
    pending,
    /// R10: Copilot's models, in its order. Valid until `deinit`.
    ready: []const Entry,
    /// R11: why the built-in rows stay: `HTTP <status>`, `timed out`, `no models`,
    /// `reply too large` or an error name. Never the body or the token. Valid until `deinit`.
    failed: []const u8,
};

/// The inner task's result.
const Got = union(enum) { canceled, ready: []const Entry, failed: []const u8 };

pub const CopilotList = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    arena: std.heap.ArenaAllocator,
    /// Tests set these before `start` (`stop_wait_ms`: before `shutdownServers`).
    deadline_ms: u32 = default_deadline_ms,
    stop_wait_ms: u32 = default_stop_wait_ms,
    fetch_fn: FetchFn = fetchAll,

    mutex: std.Io.Mutex = .init,
    state: View = .none,
    wake: ?mcp.manager.Wake = null,

    stop: std.atomic.Value(bool) = .init(false),
    /// R12: set by `stopEnd` when the outer task had not ended in time; never cleared, so a late
    /// end of the task cannot hide it.
    leaks: std.atomic.Value(bool) = .init(false),
    /// Set by the outer task as its last step (or by `start` when it could not spawn it).
    done: std.Io.Event = .unset,

    started: bool = false,
    outer: ?std.Io.Future(void) = null,
    gw: *gateway.Gateway = undefined,

    inner: ?std.Io.Future(void) = null,
    inner_done: std.Io.Event = .unset,
    got: Got = .canceled,
    reason_buf: [16]u8 = undefined,

    pub fn init(gpa: std.mem.Allocator, io: std.Io) CopilotList {
        return .{ .gpa = gpa, .io = io, .arena = .init(gpa) };
    }

    /// R8: starts the outer task and returns at once; no I/O, so the UI loop and ACP's server
    /// mutex may call it. Later calls do nothing. `gw` must outlive `deinit`.
    pub fn start(l: *CopilotList, gw: *gateway.Gateway, wake: ?mcp.manager.Wake) void {
        if (l.started) return;
        l.started = true;
        l.gw = gw;
        l.mutex.lockUncancelable(l.io);
        l.wake = wake;
        l.state = .pending;
        l.mutex.unlock(l.io);
        l.outer = l.io.concurrent(outerMain, .{l}) catch {
            // R8: before the credential is known, so no note (a user without a Copilot sign-in
            // must not see one); the built-in rows stay.
            l.finish(.none);
            return;
        };
    }

    /// The state, read under the lock.
    pub fn view(l: *CopilotList) View {
        l.mutex.lockUncancelable(l.io);
        defer l.mutex.unlock(l.io);
        return l.state;
    }

    /// R12 steps 1 and 2: the wake goes, so it never runs after a front end closed what it
    /// writes to; the outer task stops at its next poll. No wait.
    pub fn stopBegin(l: *CopilotList) void {
        l.mutex.lockUncancelable(l.io);
        l.wake = null;
        l.mutex.unlock(l.io);
        l.stop.store(true, .release);
    }

    /// R12 steps 3 and 4: waits for the outer task until `until_ms` (awake clock) at most, and
    /// marks it leaked when it has not ended by then.
    pub fn stopEnd(l: *CopilotList, until_ms: i64) void {
        if (l.outer == null) return; // never started, or it could not be spawned
        const was = l.io.swapCancelProtection(.blocked);
        defer _ = l.io.swapCancelProtection(was);
        const left = until_ms - nowMs(l.io);
        if (left > 0) l.done.waitTimeout(l.io, after(@intCast(left))) catch |e| switch (e) {
            error.Timeout => {},
            error.Canceled => unreachable, // under cancel protection
        };
        if (!l.done.isSet()) l.leaks.store(true, .release);
    }

    /// R12: cancels a request that still runs and waits for both tasks with no bound, then frees
    /// the entries. Front ends never get here with a leaked task (`Runtime.leaked`).
    pub fn deinit(l: *CopilotList) void {
        if (l.outer) |*f| f.cancel(l.io);
        l.outer = null;
        l.arena.deinit();
    }

    /// Sets the state and calls the wake, under the lock.
    fn publish(l: *CopilotList, v: View) void {
        l.mutex.lockUncancelable(l.io);
        defer l.mutex.unlock(l.io);
        l.state = v;
        if (l.wake) |w| w.f(w.ctx);
    }

    /// The outer task's last step.
    fn finish(l: *CopilotList, v: ?View) void {
        if (v) |x| l.publish(x);
        l.done.set(l.io);
    }

    fn outerMain(l: *CopilotList) void {
        const io = l.io;
        // R8: the first step, inside the task. Without a credential: no request, no note.
        const signed_in = gateway.secrets.hasCredential(l.gw, check_ref) catch |e| switch (e) {
            error.Canceled => {
                io.recancel();
                return l.finish(.none);
            },
            // R8: the credential is not known, so no note, as without one.
            error.OutOfMemory => return l.finish(.none),
        };
        if (!signed_in or l.stop.load(.acquire)) return l.finish(.none);
        // R11: after a credential was found a failure gets the note, with its error name.
        l.inner = io.concurrent(innerMain, .{l}) catch |e| return l.finish(.{ .failed = @errorName(e) });
        const t0 = nowMs(io);
        while (true) {
            l.inner_done.waitTimeout(io, after(poll_ms)) catch |e| switch (e) {
                error.Timeout => {},
                // `deinit`: never reported as a failure.
                error.Canceled => {
                    l.endInner();
                    io.recancel();
                    return l.finish(.none);
                },
            };
            if (l.inner_done.isSet()) {
                l.endInner();
                return l.finish(switch (l.got) {
                    .canceled => .none,
                    .ready => |entries| .{ .ready = entries },
                    .failed => |reason| .{ .failed = reason },
                });
            }
            if (l.stop.load(.acquire)) {
                l.endInner();
                return l.finish(.none);
            }
            if (nowMs(io) - t0 >= l.deadline_ms) {
                // Before the cancel: a lookup that cannot be interrupted must not hold the note.
                l.publish(.{ .failed = "timed out" });
                l.endInner();
                return l.finish(null);
            }
        }
    }

    /// Cancels the inner task and waits for it; for one that has ended, only collects it.
    fn endInner(l: *CopilotList) void {
        if (l.inner) |*f| f.cancel(l.io);
        l.inner = null;
    }

    fn innerMain(l: *CopilotList) void {
        l.got = l.request() catch |e| blk: {
            if (e == error.Canceled) {
                // The rule: a cancel is never swallowed. This task ends right after.
                l.io.recancel();
                break :blk .canceled;
            }
            break :blk .{ .failed = @errorName(e) };
        };
        l.inner_done.set(l.io);
    }

    /// R8, R9: the request and its reply.
    fn request(l: *CopilotList) anyerror!Got {
        const gw = l.gw;
        const p = try gateway.providers.resolve("copilot", header_model, gw.cfg.provider.map.get("copilot"));
        // The token and the headers live only in wiped memory, wiped when the request ends.
        var wiping: shared.secret.Wiping = .init(l.gpa);
        var arena = std.heap.ArenaAllocator.init(wiping.allocator());
        defer arena.deinit();
        const a = arena.allocator();
        const now_ms = std.Io.Timestamp.now(l.io, .real).toMilliseconds();
        const auth_headers = try gw.creds.headers(a, "copilot", .bearer, .oauth_token, now_ms);
        var fixed_buf: [6]net.Header = undefined;
        const headers = try std.mem.concat(a, net.Header, &.{ auth_headers, gateway.providers.fixedHeaders(p, .user, &fixed_buf) });
        const url = try std.fmt.allocPrint(a, "{s}/models", .{std.mem.trimEnd(u8, p.base_url, "/")});
        const reply = l.fetch_fn(gw.net, l.gpa, url, headers, max_reply_bytes) catch |e| {
            if (e == error.StreamTooLong) return .{ .failed = "reply too large" };
            return e;
        };
        defer l.gpa.free(reply.body);
        // R11: the status only, never the body.
        if (reply.status != 200) return .{ .failed = std.fmt.bufPrint(&l.reason_buf, "HTTP {d}", .{reply.status}) catch unreachable };
        // The parse tree goes with `scratch`; only the entries are kept.
        var scratch = std.heap.ArenaAllocator.init(l.gpa);
        defer scratch.deinit();
        const parsed = try gateway.copilot_models.parse(scratch.allocator(), reply.body);
        if (parsed.len == 0) return .{ .failed = "no models" };
        const keep = l.arena.allocator();
        const entries = try keep.alloc(Entry, parsed.len);
        for (parsed, entries) |e, *o| o.* = .{ .id = try keep.dupe(u8, e.id), .context_window = e.context_window };
        return .{ .ready = entries };
    }
};

fn fetchAll(client: *net.Client, gpa: std.mem.Allocator, url: []const u8, headers: []const net.Header, limit: usize) anyerror!net.Fetched {
    return client.fetchAll(gpa, .GET, url, headers, null, limit);
}

fn after(ms: u32) std.Io.Timeout {
    return .{ .duration = .{ .raw = .fromMilliseconds(ms), .clock = .awake } };
}

fn nowMs(io: std.Io) i64 {
    return std.Io.Timestamp.now(io, .awake).toMilliseconds();
}

// ------------------------------------------------- for tests (runtime, UI and ACP)

/// Tests: a `home/auth.json` (plain, as with `CX_NO_KEYCHAIN=1`) with a made-up Copilot token.
pub const test_auth_json = "{\"copilot\":{\"oauth\":{\"refresh_token\":\"\",\"access_token\":\"copilot-access-fake-ml\"}}}";

/// Tests: a reply that keeps `gpt-4.1` (64,000 context) and `o9-copilot-only` (none), and drops
/// an embeddings model.
pub const test_reply_body = "{\"data\":[{\"id\":\"gpt-4.1\",\"capabilities\":{\"type\":\"chat\",\"limits\":{\"max_context_window_tokens\":64000}}},{\"id\":\"o9-copilot-only\"},{\"id\":\"text-embedding-3-small\",\"capabilities\":{\"type\":\"embeddings\"}}]}";

/// Tests: a whole HTTP response, e.g. `response(a, "403 Forbidden", "{}")`.
pub fn response(a: std.mem.Allocator, status_line: []const u8, body: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a, "HTTP/1.1 {s}\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ status_line, body.len, body });
}

/// Tests: a loopback stand-in for Copilot's base URL. Each request gets `reply`; with `reply`
/// null the first request is held open, silent, until `deinit`. With `gated`, nothing is
/// answered before `open`.
pub const TestServer = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    lb: net.Loopback,
    reply: ?[]const u8,
    gated: bool,
    gate: std.Io.Event = .unset,
    /// Requests read so far.
    requests: std.atomic.Value(u32) = .init(0),
    /// The first request's `<METHOD> <target>` line and its header lines; set before
    /// `requests` becomes 1.
    first: ?[]u8 = null,
    task: std.Io.Future(void) = undefined,

    pub fn start(gpa: std.mem.Allocator, io: std.Io, reply: ?[]const u8, gated: bool) !*TestServer {
        const s = try gpa.create(TestServer);
        errdefer gpa.destroy(s);
        s.* = .{ .gpa = gpa, .io = io, .lb = try net.Loopback.listen(io), .reply = reply, .gated = gated };
        errdefer s.lb.deinit(io);
        s.task = try io.concurrent(serve, .{s});
        return s;
    }

    fn serve(s: *TestServer) void {
        while (true) {
            var req = s.lb.acceptRequest(s.gpa, s.io, 1 << 10) catch return;
            if (s.first == null) s.first = std.fmt.allocPrint(s.gpa, "{s} {s}\n{s}", .{ req.method, req.target, req.head }) catch null;
            req.deinit(s.gpa);
            _ = s.requests.fetchAdd(1, .release);
            if (s.gated) s.gate.wait(s.io) catch return;
            const bytes = s.reply orelse {
                s.io.sleep(.fromSeconds(60), .awake) catch {};
                return;
            };
            s.lb.respondRaw(s.io, bytes) catch {};
        }
    }

    /// Lets a gated server answer.
    pub fn open(s: *TestServer) void {
        s.gate.set(s.io);
    }

    /// A config with `fake/m` as the model and this server as Copilot's base URL.
    pub fn config(s: *const TestServer, a: std.mem.Allocator) ![]const u8 {
        return std.fmt.allocPrint(a, "{{\"model\":\"fake/m\",\"provider\":{{\"copilot\":{{\"baseURL\":\"http://127.0.0.1:{d}\"}}}}}}", .{s.lb.port()});
    }

    pub fn deinit(s: *TestServer) void {
        s.task.cancel(s.io);
        s.lb.deinit(s.io);
        if (s.first) |f| s.gpa.free(f);
        s.gpa.destroy(s);
    }
};
```

What shows a note (R8, R11): a failure before the credential is known (the outer task cannot be spawned, or the credential check runs out of memory) publishes `none`, as for a user who is not signed in, so no note appears without a Copilot sign-in. Every failure after a credential was found (the inner task cannot be spawned, the request fails, times out, or the reply is bad) publishes `failed` with its reason, and the UI notes it.

- [ ] **Step 4: Wire it into the runtime**

In `src/runtime/runtime.zig`, after Task 1's

```zig
pub const model_list = @import("model_list.zig");
```

add

```zig
/// ML R8–R12: Copilot's own model list, fetched once per runtime in the background.
pub const copilot_list = @import("copilot_list.zig");
pub const CopilotView = copilot_list.View;
```

In `Runtime`, after `secrets_list: []const []const u8 = &.{},` add:

```zig
    /// ML R8–R12: Copilot's model list. `startCopilotList` starts it; `shutdownServers` stops it.
    copilot: copilot_list.CopilotList,
```

In `initWith`, in `rt.* = .{ … }`, after `.secrets_wiping = .init(gpa),` add:

```zig
            .copilot = .init(gpa, io),
```

Replace `shutdownServers` and `leaked`:

```zig
    /// M4a R20: the language servers end on a task of their own while the MCP servers end, so
    /// ending cx takes no longer than MCP's bound (M3a R17). The front ends call this where they
    /// called `mcp.shutdown()`.
    pub fn shutdownServers(self: *Runtime) void {
        var f = self.io.concurrent(lsp.Manager.shutdown, .{&self.lsp}) catch {
            self.mcp.shutdown();
            self.lsp.shutdown();
            return;
        };
        self.mcp.shutdown();
        f.await(self.io);
    }

    /// C1 R33: an MCP transport or a language server's client was left to a task or call that
    /// may still use this runtime. Front ends check it after `shutdownServers` and end the
    /// process instead of calling `deinit`.
    pub fn leaked(self: *const Runtime) bool {
        return self.mcp.leaked() or self.lsp.leaked();
    }
```

with

```zig
    /// M4a R20: the language servers end on a task of their own while the MCP servers end, so
    /// ending cx takes no longer than MCP's bound (M3a R17). The front ends call this where they
    /// called `mcp.shutdown()`. ML R12: first the Copilot list's wake goes and its request is
    /// told to stop; it ends alongside, and is waited for until `copilot.stop_wait_ms` after
    /// this call at most, else it is marked leaked.
    pub fn shutdownServers(self: *Runtime) void {
        const until = std.Io.Timestamp.now(self.io, .awake).toMilliseconds() + self.copilot.stop_wait_ms;
        self.copilot.stopBegin();
        defer self.copilot.stopEnd(until);
        var f = self.io.concurrent(lsp.Manager.shutdown, .{&self.lsp}) catch {
            self.mcp.shutdown();
            self.lsp.shutdown();
            return;
        };
        self.mcp.shutdown();
        f.await(self.io);
    }

    /// C1 R33: an MCP transport or a language server's client was left to a task or call that
    /// may still use this runtime; ML R12: or the Copilot list's request. Front ends check it
    /// after `shutdownServers` and end the process instead of calling `deinit`.
    pub fn leaked(self: *const Runtime) bool {
        return self.mcp.leaked() or self.lsp.leaked() or self.copilot.leaks.load(.acquire);
    }

    /// ML R8: starts this runtime's one Copilot model-list attempt on a task of its own and
    /// returns at once: no I/O, so the UI loop and ACP's server mutex may call it. Later calls do
    /// nothing. `wake`, when set, is called when the list is in or failed, until
    /// `shutdownServers`.
    pub fn startCopilotList(self: *Runtime, wake: ?mcp.manager.Wake) void {
        self.copilot.start(&self.gw, wake);
    }

    /// ML R10, R11: what the attempt has come to, read under the list's lock. A `ready` list and
    /// a `failed` reason stay valid until `deinit`.
    pub fn copilotList(self: *Runtime) CopilotView {
        return self.copilot.view();
    }
```

In `deinit`, replace

```zig
        const gpa = self.gpa;
        // First: servers use env, net, the gateway (redaction) and the config's lists.
        self.mcp.deinit();
```

with

```zig
        const gpa = self.gpa;
        // ML R12: first: the Copilot request uses the gateway, its credentials, net and the
        // config. Waits for both of its tasks with no bound.
        self.copilot.deinit();
        // Then: servers use env, net, the gateway (redaction) and the config's lists.
        self.mcp.deinit();
```

- [ ] **Step 5: Run the tests to verify they pass**

Run: `zig build test -Dtest-filter="ML R" --summary failures`
Expected: PASS, including the six new tests in `src/runtime/copilot_list_test.zig` and Tasks 1–4's.
Run: `zig build test -Dtest-filter="C1 R33" --summary failures`
Expected: PASS ("Runtime.leaked is true when either manager leaked": a runtime that never started the list has no leak).
Run: `zig build test -Dtest-filter="M4a R20" --summary failures`
Expected: PASS.
Run: `wc -l src/runtime/runtime.zig src/runtime/copilot_list.zig src/runtime/copilot_list_test.zig`
Expected: `runtime.zig` about 990, the others under 400; all under 1,500.

- [ ] **Step 6: Check the rules the scripts enforce**

Run: `task lint`
Expected: exit 0: no import past a front door (`copilot_list.zig` imports `gateway.zig`, `mcp.zig` and `shared.zig` only), no network API outside `src/shared/net.zig` (the test server uses `shared.net.Loopback`), no file over 1,500 lines.

- [ ] **Step 7: Run the whole check**

Run: `timeout 2400 task ci`
Expected: exit 0. No front end starts the list yet, so ACP and UI tests are unchanged.

- [ ] **Step 8: Commit**

```bash
git add src/runtime/copilot_list.zig src/runtime/copilot_list_test.zig src/runtime/runtime.zig
git commit -m "feat(runtime): Copilot's model list, fetched once in the background, with a bounded shutdown (ML R8, R11, R12)

Claude-Session: https://claude.ai/code/session_013kg9L3isTJdk8x68gw6yuv"
```

---

### Task 6: The fetched Copilot rows in both model lists, and the terminal's note

**Implements:** R10, R11 (the note), R8 (the start in both front ends)

**Files:**
- Create: `src/ui/copilot_list_ui.zig` — `State`, `note_fmt`, `startCopilotList`, `pollCopilotList`, `deinit`, `rebuildPicker`
- Create: `src/ui/copilot_list_test.zig` — the TestUi tests (ML R8, R10, R11)
- Modify: `src/runtime/model_list.zig` — new `configRefs`, `withCopilot`, `builtinRow`, `appendFetched`, and the `config` import; Task 1's `catalog` renamed `builtCatalog` (its config part now `configRefs`) behind a new `catalog`; a new test
- Modify: `src/runtime/copilot_list_test.zig` — one new test (`model_list.catalog` once the list is ready)
- Modify: `src/ui/commands.zig` — Task 2's `modelItems` and `detailOf` gain `fetched`; new `fetchedEntry`; Task 2's tests' calls; a new test
- Modify: `src/ui/picker.zig` — `Picker`: new `selectedLabel`, `setFilter`, `selectLabel`; a new test
- Modify: `src/ui/app.zig` — `App` field `copilot` (after `model: ?[]u8 = null,`); `App.command`'s `.model` branch (Task 2's `modelItems` call)
- Modify: `src/ui/run.zig` — import, `Ui` field `copilot` (after `loaded: bool = false,`), `Ui.main` loop, `Ui.finishLoading` (its last lines), `Ui.leave` (after `ui.app.deinit();`)
- Modify: `src/ui/test_ui.zig` — `TestUi.Extra.copilot_deadline_ms`, `TestUi.initExtra`, new `TestUi.waitCopilotList`
- Modify: `src/ui/ui.zig` — test block
- Modify: `src/acp/sessions.zig` — `Sessions` field `copilot_stop_wait_ms` (after `on_sweep`), `Sessions.startProject` (after `mcpEvents(rt, x.o.diag);`), the test `Home.init`; a new test
- Modify: `src/acp/dispatch.zig` — the test `Live.initWith` (after `l.x.init(…)`)
- Test: `src/runtime/model_list.zig`, `src/runtime/copilot_list_test.zig`, `src/ui/commands.zig`, `src/ui/picker.zig`, `src/ui/copilot_list_test.zig`, `src/acp/sessions.zig`

**Interfaces:**
- Consumes:
  - Task 1: `runtime.model_list.catalog(a: std.mem.Allocator, rt: *Runtime) error{ OutOfMemory, Canceled }![]const []const u8` (its body as Task 1 wrote it), `runtime.model_list.withCurrent(a, current: []const u8, cat: []const []const u8) error{OutOfMemory}![]const []const u8`, and the private `appendNew(a: std.mem.Allocator, out: *std.ArrayList([]const u8), ref: []const u8) error{OutOfMemory}!void` in `src/runtime/model_list.zig`, which imports `gateway` and `Runtime` and has `const T = std.testing;`; `Runtime.cfg: config.Config` (`provider: std.json.ArrayHashMap(ProviderConfig)`, insertion order; `ProviderConfig.models: ?[]const []const u8`), `config` being `src/config/config.zig`.
  - Task 2: `App.catalog: ?[]const []const u8` (after `ledger` in `App`), set in `Ui.finishLoading` by `ui.app.catalog = l.models;` right before `try ui.app.loaded(l.model, ui.now());`; in `src/ui/commands.zig` `modelItems(arena, current: ?[]const u8, catalog: ?[]const []const u8) ![]const picker.Item`, `fn contextDetail(arena, m: gateway.models.Model) ![]const u8`, `fn tableModel(ref) ?gateway.models.Model`, `fn detailOf(arena, ref, cat) ![]const u8`, and in `App.command` `const items = try commands.modelItems(a, app.model, app.catalog);`.
  - Task 4: `gateway.copilot_models.Entry`.
  - Task 5: `Runtime.startCopilotList(self, wake: ?mcp.manager.Wake) void`, `Runtime.copilotList(self) CopilotView`, `runtime.CopilotView` (`none`, `pending`, `ready: []const Entry`, `failed: []const u8`), `Runtime.copilot.deadline_ms`, `Runtime.copilot.stop_wait_ms`, `runtime.copilot_list.TestServer`, `.response`, `.test_auth_json`, `.test_reply_body`.
  - `Ui.wake(ctx: *anyopaque) void` and `Ui.tty` (`src/ui/run.zig`); `App.noteFmt(app, comptime fmt, args, s: style.Style) !void`; `App.list: ?List` with `List.picker`, `List.of` (`.models`), `List.seen`; `App.finished: std.ArrayList(Row)`; `App.resized(app, size: Size) void`; `picker.Picker` fields `gpa`, `title`, `items`, `filter: std.ArrayList(u8)`, `matches: std.ArrayList(u32)`, `selected`, private `update(p) !void`, `max_filter_bytes`; `footer.tokens(arena, n: u64) ![]const u8`.
  - `TestUi.initExtra(script, config, files: []const [2][]const u8, extra: Extra) !*TestUi`, `TestUi.typed(bytes, at: i64) !void`; `Home.init(h, user_config, .{})`, `Home.dir(h, a, sub)`, `Sessions.create(x, cwd) Error!*AcpSession`, `Sessions.models(x, a, s) ![]const []const u8`, `AcpSession.rt(s) *runtime.Runtime`, `Sessions.on_sweep` (`src/acp/sessions.zig`); dispatch's test `Live.initWith(l, user_config, gpa) !void` and `Server.sessions: sessions.Sessions` (`src/acp/dispatch.zig`).
- Produces:
  - `runtime.model_list.configRefs(a: std.mem.Allocator, cfg: *const config.Config) error{OutOfMemory}![]const []const u8` (no I/O: the config's `<id>/<model>` refs, each once).
  - `runtime.model_list.withCopilot(a: std.mem.Allocator, cat: []const []const u8, fetched: []const gateway.copilot_models.Entry, cfg_refs: []const []const u8) error{OutOfMemory}![]const []const u8`; `runtime.model_list.catalog` applies it, with `configRefs(a, &rt.cfg)`, when `rt.copilotList()` is `ready`, and so does `copilot_list_ui.pollCopilotList` on `App.catalog`. No second credential check in either.
  - `commands.modelItems(arena: std.mem.Allocator, current: ?[]const u8, catalog: ?[]const []const u8, fetched: []const gateway.copilot_models.Entry) ![]const picker.Item`.
  - `App.copilot: []const gateway.copilot_models.Entry = &.{}` (borrowed from the runtime).
  - `Picker.selectedLabel(p: *const Picker) ?[]const u8`, `Picker.setFilter(p: *Picker, text: []const u8) !void`, `Picker.selectLabel(p: *Picker, label: []const u8) void`.
  - `copilot_list_ui.note_fmt` (the R11 line's format), `copilot_list_ui.startCopilotList(ui: *Ui) void`, `copilot_list_ui.pollCopilotList(ui: *Ui) !void`, `copilot_list_ui.deinit(ui: *Ui) void`, `copilot_list_ui.State`.
  - `TestUi.Extra.copilot_deadline_ms: ?u32 = null`, `TestUi.waitCopilotList(t: *TestUi, ms: i64) !void`.
  - `Sessions.copilot_stop_wait_ms: ?u32 = null` (test only; the ACP test homes `Home` and `Live` set it to 60,000, as `TestUi` sets `stop_wait_ms`).

- [ ] **Step 1: Write the failing unit tests**

Append to `src/runtime/model_list.zig`:

```zig
test "ML R10: withCopilot puts Copilot's rows where its first built-in row was, drops the other built-in ones, keeps config refs" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const fetched = [_]gateway.copilot_models.Entry{
        .{ .id = "o9-copilot-only", .context_window = null },
        .{ .id = "gpt-4.1", .context_window = 64_000 },
    };
    const Case = struct { cat: []const []const u8, cfg: []const []const u8, want: []const []const u8 };
    for ([_]Case{
        // Built-ins of another provider, Copilot's built-ins, then config refs: one equal to a
        // fetched id (it stays at the fetched place), one Copilot does not list.
        .{
            .cat = &.{ "anthropic/claude-opus-5-5", "copilot/claude-sonnet-5", "copilot/gpt-4.1", "copilot/gpt-5-mini", "fake/m", "copilot/o9-copilot-only", "copilot/mine" },
            .cfg = &.{ "fake/m", "copilot/o9-copilot-only", "copilot/mine" },
            .want = &.{ "anthropic/claude-opus-5-5", "copilot/o9-copilot-only", "copilot/gpt-4.1", "fake/m", "copilot/mine" },
        },
        // R10 "config entries still follow": a config ref that is a built-in Copilot id Copilot
        // did not list stays, after the fetched rows (`builtCatalog` had it at its built-in place).
        .{
            .cat = &.{ "anthropic/claude-opus-5-5", "copilot/claude-sonnet-5", "copilot/gpt-4.1", "copilot/gpt-5-mini", "fake/m" },
            .cfg = &.{ "fake/m", "copilot/gpt-5-mini" },
            .want = &.{ "anthropic/claude-opus-5-5", "copilot/o9-copilot-only", "copilot/gpt-4.1", "fake/m", "copilot/gpt-5-mini" },
        },
        // No built-in Copilot row: after the last built-in row.
        .{ .cat = &.{ "anthropic/claude-opus-5-5", "fake/m" }, .cfg = &.{"fake/m"}, .want = &.{ "anthropic/claude-opus-5-5", "copilot/o9-copilot-only", "copilot/gpt-4.1", "fake/m" } },
        // No built-in row at all: first.
        .{ .cat = &.{"fake/m"}, .cfg = &.{"fake/m"}, .want = &.{ "copilot/o9-copilot-only", "copilot/gpt-4.1", "fake/m" } },
        .{ .cat = &.{}, .cfg = &.{}, .want = &.{ "copilot/o9-copilot-only", "copilot/gpt-4.1" } },
    }) |c| {
        const got = try withCopilot(a, c.cat, &fetched, c.cfg);
        try T.expectEqual(c.want.len, got.len);
        for (c.want, got) |w, g| try T.expectEqualStrings(w, g);
    }
}
```

Append to `src/runtime/copilot_list_test.zig`:

```zig
test "ML R10: model_list.catalog takes Copilot's list in once it is ready" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const server = try TestServer.start(T.allocator, T.io, try copilot_list.response(a, "200 OK", copilot_list.test_reply_body), false);
    defer server.deinit();
    const r = try Rig.init(try server.config(a), true);
    defer r.deinit();
    // Before: the built-in Copilot rows (only Copilot has a credential here).
    const before = try runtime.model_list.catalog(a, r.rt);
    try T.expect(before.len > 2);
    try T.expectEqualStrings("copilot/claude-sonnet-5", before[0]);
    r.rt.startCopilotList(null);
    try T.expect((try settle(r.rt, 5000)) == .ready);
    const got = try runtime.model_list.catalog(a, r.rt);
    try T.expectEqual(@as(usize, 2), got.len);
    try T.expectEqualStrings("copilot/gpt-4.1", got[0]);
    try T.expectEqualStrings("copilot/o9-copilot-only", got[1]);
}
```

Append to `src/ui/commands.zig`:

```zig
test "ML R10: a model Copilot listed shows Copilot's context, else the table's, else from Copilot; config gives way" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const cat = [_][]const u8{ "copilot/gpt-4.1", "copilot/gpt-5-mini", "copilot/o9-copilot-only", "fake/x" };
    const fetched = [_]gateway.copilot_models.Entry{
        .{ .id = "gpt-4.1", .context_window = 64_000 },
        .{ .id = "gpt-5-mini", .context_window = null },
        .{ .id = "o9-copilot-only", .context_window = null },
    };
    const items = try modelItems(a, null, &cat, &fetched);
    // `copilot/o9-copilot-only` is in the list but not in the table: without `fetched` it would
    // show `from config`.
    const details = [_][]const u8{ "64.0k context", "128.0k context", "from Copilot", "from config" };
    try std.testing.expectEqual(cat.len, items.len);
    for (items, cat, details) |it, l, d| {
        try std.testing.expectEqualStrings(l, it.label);
        try std.testing.expectEqualStrings(d, it.detail);
    }
}
```

Append to `src/ui/picker.zig`:

```zig
test "ML R10: setFilter ranks again; selectLabel finds a row by its label, else takes the first" {
    var p = try Picker.init(std.testing.allocator, "Model", &.{ .{ .label = "a/one" }, .{ .label = "b/two" }, .{ .label = "c/three" } });
    defer p.deinit();
    try p.setFilter("t");
    try std.testing.expectEqualStrings("t", p.filter.items);
    try std.testing.expectEqual(@as(usize, 2), p.matches.items.len); // b/two and c/three
    p.selectLabel("c/three");
    try std.testing.expectEqualStrings("c/three", p.selectedLabel().?);
    p.selectLabel("a/one"); // filtered out
    try std.testing.expectEqual(@as(usize, 0), p.selected);
    try p.setFilter("zzz");
    try std.testing.expectEqual(@as(?[]const u8, null), p.selectedLabel());
}
```

- [ ] **Step 2: Run them to verify they fail**

Run: `zig build test -Dtest-filter="ML R10" --summary failures`
Expected: FAIL to compile: `use of undeclared identifier 'withCopilot'` (model_list.zig), `expected 3 argument(s), found 4` (commands.zig), `no field or member function named 'setFilter' in 'ui.picker.Picker'` (picker.zig).

- [ ] **Step 3: The merge, and the catalog that uses it**

In `src/runtime/model_list.zig`, after `const Runtime = @import("runtime.zig").Runtime;` add

```zig
const config = @import("../config/config.zig");
```

Replace Task 1's `pub fn catalog` (its doc comment and body) with:

```zig
/// ML R1, R10: `builtCatalog`, with Copilot's own list in place of the built-in `copilot/` rows
/// once `rt.copilotList()` is ready (`withCopilot`). In `a`.
pub fn catalog(a: std.mem.Allocator, rt: *Runtime) error{ OutOfMemory, Canceled }![]const []const u8 {
    const cat = try builtCatalog(a, rt);
    return switch (rt.copilotList()) {
        .ready => |fetched| try withCopilot(a, cat, fetched, try configRefs(a, &rt.cfg)),
        .none, .pending, .failed => cat,
    };
}

/// ML R1: the built-in models of providers with a credential, in table order, then
/// `configRefs`, each once. In `a`.
fn builtCatalog(a: std.mem.Allocator, rt: *Runtime) error{ OutOfMemory, Canceled }![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var checked: std.StringHashMapUnmanaged(bool) = .empty;
    for (gateway.models.table) |m| {
        const ref = try std.fmt.allocPrint(a, "{s}/{s}", .{ m.provider, m.id });
        const got = try checked.getOrPut(a, m.provider);
        if (!got.found_existing) got.value_ptr.* = try gateway.secrets.hasCredential(&rt.gw, ref);
        if (got.value_ptr.*) try appendNew(a, &out, ref);
    }
    for (try configRefs(a, &rt.cfg)) |ref| try appendNew(a, &out, ref);
    return out.items;
}

/// ML R1, R10: `<id>/<model>` for each model a `provider.<id>.models` entry of `cfg` lists, in
/// config order, each once. Reads only `cfg`: no I/O, no credential check. In `a`.
pub fn configRefs(a: std.mem.Allocator, cfg: *const config.Config) error{OutOfMemory}![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var it = cfg.provider.map.iterator();
    while (it.next()) |e| for (e.value_ptr.models orelse &.{}) |m| {
        try appendNew(a, &out, try std.fmt.allocPrint(a, "{s}/{s}", .{ e.key_ptr.*, m }));
    };
    return out.items;
}
```

(`builtCatalog` is Task 1's `catalog` with its config loop moved into `configRefs`; the order it returns is unchanged, so Task 1's ML R1 tests still hold.)

After `withCurrent`, add:

```zig
/// ML R10: rebuilt from three parts, each ref once: the built-in rows of `cat` (from
/// `builtCatalog` or `App.catalog`) other than `copilot/` ones, in order; `copilot/<id>` for each
/// `fetched` entry, in Copilot's order, where the first built-in `copilot/` row was (after the
/// last built-in row when there is none); then `cfg_refs` (`configRefs`). So a config ref stays
/// even when it names a built-in Copilot model Copilot did not list; one equal to a fetched ref
/// stays at the fetched place, and one equal to a kept built-in row at that row. In `a`.
pub fn withCopilot(a: std.mem.Allocator, cat: []const []const u8, fetched: []const gateway.copilot_models.Entry, cfg_refs: []const []const u8) error{OutOfMemory}![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var placed = false;
    for (cat) |ref| {
        const m = builtinRow(ref) orelse continue;
        if (std.mem.eql(u8, m.provider, "copilot")) {
            if (!placed) try appendFetched(a, &out, fetched);
            placed = true;
            continue;
        }
        try appendNew(a, &out, ref);
    }
    if (!placed) try appendFetched(a, &out, fetched);
    for (cfg_refs) |ref| try appendNew(a, &out, ref);
    return out.items;
}

/// The row of the built-in table that `ref` names.
fn builtinRow(ref: []const u8) ?gateway.models.Model {
    const r = gateway.models.splitRef(ref) catch return null;
    for (gateway.models.table) |m| {
        if (std.mem.eql(u8, m.provider, r.provider) and std.mem.eql(u8, m.id, r.model)) return m;
    }
    return null;
}

fn appendFetched(a: std.mem.Allocator, out: *std.ArrayList([]const u8), fetched: []const gateway.copilot_models.Entry) error{OutOfMemory}!void {
    for (fetched) |e| try appendNew(a, out, try std.fmt.allocPrint(a, "copilot/{s}", .{e.id}));
}
```

- [ ] **Step 4: The picker's rows show Copilot's context windows**

In `src/ui/commands.zig`, in Task 2's `modelItems`, change the signature line and the doc comment's last sentence:

```zig
/// ML R4: `current` first (unless null or empty), then `catalog` (`App.catalog`) without it.
/// The detail is the context window for a model of the built-in table, `from config` for one
/// that only config can have put in `catalog`, and none for a current model in neither. ML R10:
/// for a model in `fetched` (Copilot's own list, `App.copilot`), Copilot's context window, else
/// the table's, else `from Copilot`. With a null `catalog` (an `App` that never loaded, in
/// tests) every model of the table.
pub fn modelItems(arena: std.mem.Allocator, current: ?[]const u8, catalog: ?[]const []const u8, fetched: []const gateway.copilot_models.Entry) ![]const picker.Item {
```

and in its body replace

```zig
    for (refs, out) |ref, *o| o.* = .{ .label = ref, .detail = try detailOf(arena, ref, cat) };
```

with

```zig
    for (refs, out) |ref, *o| o.* = .{ .label = ref, .detail = try detailOf(arena, ref, cat, fetched) };
```

Replace Task 2's `detailOf` with:

```zig
/// ML R4, R10: `"<n> context"`, `from config`, `from Copilot`, or empty. A fetched entry wins
/// over config.
fn detailOf(arena: std.mem.Allocator, ref: []const u8, cat: []const []const u8, fetched: []const gateway.copilot_models.Entry) ![]const u8 {
    if (fetchedEntry(ref, fetched)) |e| {
        if (e.context_window) |n| return std.fmt.allocPrint(arena, "{s} context", .{try footer.tokens(arena, n)});
        if (tableModel(ref)) |m| return contextDetail(arena, m);
        return "from Copilot";
    }
    if (tableModel(ref)) |m| return contextDetail(arena, m);
    for (cat) |x| if (std.mem.eql(u8, x, ref)) return "from config";
    return "";
}

/// ML R10: the entry of Copilot's list that `ref` (`copilot/<id>`) names.
fn fetchedEntry(ref: []const u8, fetched: []const gateway.copilot_models.Entry) ?gateway.copilot_models.Entry {
    const prefix = "copilot/";
    if (!std.mem.startsWith(u8, ref, prefix)) return null;
    for (fetched) |e| if (std.mem.eql(u8, e.id, ref[prefix.len..])) return e;
    return null;
}
```

Update Task 2's test calls in `src/ui/commands.zig`: every call `modelItems(a, X, Y)` with three arguments gets `&.{}` as the fourth (the pattern matches only calls with exactly three; Step 1's four-argument call is left alone; BSD `sed` as on macOS):

```bash
sed -i '' -E 's/modelItems\(a, ([^(),]*, [^(),]*)\)/modelItems(a, \1, \&.{})/g' src/ui/commands.zig
grep -n "modelItems(" src/ui/commands.zig
```

Expected `grep` output: the `pub fn modelItems(arena: …, fetched: …)` line, `modelItems(a, null, null, &.{})` (the R27 `/cost` test), `modelItems(a, "fake/m", &cat, &.{})`, `modelItems(a, "zz/q", &cat, &.{})`, `modelItems(a, none, &cat, &.{})` and Step 1's `modelItems(a, null, &cat, &fetched)`; no call with three arguments.

In `src/ui/app.zig` `App`, after

```zig
    /// Null while loading; owned.
    model: ?[]u8 = null,
```

add

```zig
    /// ML R10: Copilot's own model list once it is in, for the details of `/model`; borrowed from
    /// the runtime, which outlives the `App`.
    copilot: []const gateway.copilot_models.Entry = &.{},
```

and in `App.command`'s `.model` branch replace

```zig
                const items = try commands.modelItems(a, app.model, app.catalog);
```

with

```zig
                const items = try commands.modelItems(a, app.model, app.catalog, app.copilot);
```

- [ ] **Step 5: The picker keeps the filter and the chosen row**

In `src/ui/picker.zig` `Picker`, after `pub fn deinit`, add:

```zig
    /// ML R10: the label of the chosen row; null when nothing matches.
    pub fn selectedLabel(p: *const Picker) ?[]const u8 {
        if (p.selected >= p.matches.items.len) return null;
        return p.items[p.matches.items[p.selected]].label;
    }

    /// ML R10: the filter becomes `text` (as `filter` holds it: already stripped), cut at
    /// `max_filter_bytes`, and the items are ranked again; the best match is chosen.
    pub fn setFilter(p: *Picker, text: []const u8) !void {
        p.filter.clearRetainingCapacity();
        try p.filter.appendSlice(p.gpa, text[0..@min(text.len, max_filter_bytes)]);
        try p.update();
    }

    /// ML R10: chooses the matching row labelled `label`, else the first one.
    pub fn selectLabel(p: *Picker, label: []const u8) void {
        for (p.matches.items, 0..) |m, i| if (std.mem.eql(u8, p.items[m].label, label)) {
            p.selected = i;
            return;
        };
        p.selected = 0;
    }
```

- [ ] **Step 6: Run the unit tests to verify they pass**

Run: `zig build test -Dtest-filter="ML R" --summary failures`
Expected: PASS, including the four new tests and Task 2's ML R3, R4, R6 tests.
Run: `wc -l src/ui/app.zig src/ui/commands.zig src/ui/picker.zig src/runtime/model_list.zig`
Expected: `app.zig` about 1,335, `commands.zig` about 910; all under 1,500.

- [ ] **Step 7: Write the failing front-end tests**

Create `src/ui/copilot_list_test.zig`:

```zig
//! ML R8, R10, R11: the terminal UI with Copilot's model list, against a loopback stand-in for
//! Copilot's base URL. The made-up token is in the temp home's plain `auth.json`.
const std = @import("std");
const runtime = @import("../runtime/runtime.zig");
const copilot_list_ui = @import("copilot_list_ui.zig");
const picker = @import("picker.zig");
const App = @import("app.zig").App;
const TestUi = @import("test_ui.zig").TestUi;
const cl = runtime.copilot_list;
const T = std.testing;

const signed_in = [_][2][]const u8{.{ "home/auth.json", cl.test_auth_json }};

fn item(items: []const picker.Item, label: []const u8) ?picker.Item {
    for (items) |i| if (std.mem.eql(u8, i.label, label)) return i;
    return null;
}

fn listed(refs: []const []const u8, ref: []const u8) bool {
    for (refs) |r| if (std.mem.eql(u8, r, ref)) return true;
    return false;
}

/// Finished rows that start like the R11 line; each must be dim. The start fits any width, so a
/// line that wraps counts once.
fn noteRows(app: *const App) !usize {
    var n: usize = 0;
    for (app.finished.items) |r| {
        if (r.spans.len == 0 or !std.mem.startsWith(u8, r.spans[0].text, "could not get your Copilot")) continue;
        try T.expect(r.spans[0].style.fg == .gray);
        n += 1;
    }
    return n;
}

/// The text of every finished row, rows joined by a space and runs of spaces made one, so a
/// wrapped line reads as it was written.
fn finishedText(a: std.mem.Allocator, app: *const App) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (app.finished.items) |r| {
        try out.append(a, ' ');
        for (r.spans) |s| for (s.text) |c| {
            if (c == ' ' and out.items[out.items.len - 1] == ' ') continue;
            try out.append(a, c);
        };
    }
    return out.items;
}

test "ML R10: once Copilot's list is in, /model lists its models in place of the built-in Copilot rows" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const server = try cl.TestServer.start(T.allocator, T.io, try cl.response(a, "200 OK", cl.test_reply_body), false);
    defer server.deinit();
    const t = try TestUi.initExtra("", try server.config(a), &signed_in, .{});
    defer t.deinit();
    // Loading listed the built-in rows: Copilot has a credential.
    try T.expect(listed(t.ui.app.catalog.?, "copilot/claude-sonnet-5"));
    try t.waitCopilotList(5000);
    try t.typed("/model\r", 1);
    const items = t.ui.app.list.?.picker.items;
    try T.expectEqual(@as(usize, 3), items.len);
    try T.expectEqualStrings("fake/m", items[0].label);
    try T.expectEqualStrings("copilot/gpt-4.1", items[1].label);
    try T.expectEqualStrings("64.0k context", items[1].detail);
    try T.expectEqualStrings("copilot/o9-copilot-only", items[2].label);
    try T.expectEqualStrings("from Copilot", items[2].detail);
    try T.expect(item(items, "copilot/claude-sonnet-5") == null);
    try T.expectEqual(@as(u32, 1), server.requests.load(.acquire));
    try T.expectEqual(@as(usize, 0), try noteRows(&t.ui.app));
}

test "ML R10: a /model list that is open when Copilot's list comes is rebuilt, with its filter and chosen row" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const server = try cl.TestServer.start(T.allocator, T.io, try cl.response(a, "200 OK", cl.test_reply_body), true);
    defer server.deinit();
    const t = try TestUi.initExtra("", try server.config(a), &signed_in, .{});
    defer t.deinit();
    try t.typed("/model\r", 1);
    try t.typed("4.1", 1);
    {
        const p = &t.ui.app.list.?.picker;
        try T.expect(item(p.items, "copilot/claude-sonnet-5") != null);
        try T.expectEqualStrings("copilot/gpt-4.1", p.selectedLabel().?);
    }
    server.open();
    try t.waitCopilotList(5000);
    const l = &t.ui.app.list.?;
    try T.expect(l.of == .models);
    try T.expectEqualStrings("4.1", l.picker.filter.items);
    try T.expect(item(l.picker.items, "copilot/o9-copilot-only") != null);
    try T.expect(item(l.picker.items, "copilot/claude-sonnet-5") == null);
    try T.expectEqualStrings("copilot/gpt-4.1", l.picker.selectedLabel().?);
    try T.expectEqualStrings("64.0k context", item(l.picker.items, "copilot/gpt-4.1").?.detail);
    // Another row may be the chosen one now: Enter waits for a frame that shows it.
    try T.expect(!l.seen);
}

test "ML R11: HTTP 403, an empty list and no answer each print one dim line and keep the built-in Copilot rows" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Case = struct { reply: ?[]const u8, deadline_ms: ?u32, reason: []const u8 };
    const cases = [_]Case{
        .{ .reply = try cl.response(a, "403 Forbidden", "{\"message\":\"not for this account\"}"), .deadline_ms = null, .reason = "HTTP 403" },
        .{ .reply = try cl.response(a, "200 OK", "{\"data\":[]}"), .deadline_ms = null, .reason = "no models" },
        .{ .reply = null, .deadline_ms = 200, .reason = "timed out" },
    };
    for (cases) |c| {
        const server = try cl.TestServer.start(T.allocator, T.io, c.reply, false);
        defer server.deinit();
        const t = try TestUi.initExtra("", try server.config(a), &signed_in, .{ .copilot_deadline_ms = c.deadline_ms });
        defer t.deinit();
        try t.waitCopilotList(5000);
        // Once only, however often the loop looks.
        try copilot_list_ui.pollCopilotList(&t.ui);
        try copilot_list_ui.pollCopilotList(&t.ui);
        const line = try std.fmt.allocPrint(a, copilot_list_ui.note_fmt, .{c.reason});
        try T.expectEqual(@as(usize, 1), try noteRows(&t.ui.app));
        try T.expect(std.mem.indexOf(u8, try finishedText(a, &t.ui.app), line) != null);
        try t.typed("/model\r", 1);
        try T.expect(item(t.ui.app.list.?.picker.items, "copilot/claude-sonnet-5") != null);
    }
}

test "ML R8: without a Copilot credential no request is sent and no line is printed" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const server = try cl.TestServer.start(T.allocator, T.io, try cl.response(a, "200 OK", cl.test_reply_body), false);
    defer server.deinit();
    const t = try TestUi.initExtra("", try server.config(a), &.{}, .{});
    defer t.deinit();
    try t.waitCopilotList(5000);
    try T.expect(t.ui.rt.?.copilotList() == .none);
    try T.expectEqual(@as(u32, 0), server.requests.load(.acquire));
    try T.expectEqual(@as(usize, 0), try noteRows(&t.ui.app));
}
```

In `src/ui/ui.zig`'s test block, after `_ = @import("title_test.zig");` add:

```zig
    _ = @import("copilot_list_test.zig");
```

Append to `src/acp/sessions.zig`:

```zig
test "ML R8, R10: a project's runtime asks Copilot once; the next sweep lists Copilot's models" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cl = runtime.copilot_list;
    const server = try cl.TestServer.start(T.allocator, T.io, try cl.response(a, "200 OK", cl.test_reply_body), false);
    defer server.deinit();
    var h: Home = undefined;
    try h.init(try server.config(a), .{});
    defer h.deinit();
    try h.tmp.dir.writeFile(T.io, .{ .sub_path = "home/.cx/auth.json", .data = cl.test_auth_json });
    const s = try h.s.create(try h.dir(a, "p0"));
    for (0..2000) |_| {
        if (s.rt().copilotList() != .pending) break;
        try T.io.sleep(.fromMilliseconds(5), .awake);
    }
    try T.expect(s.rt().copilotList() == .ready);
    const list = try h.s.models(a, s);
    var fetched_only = false;
    for (list) |m| {
        try T.expect(!std.mem.eql(u8, m, "copilot/claude-sonnet-5"));
        if (std.mem.eql(u8, m, "copilot/o9-copilot-only")) fetched_only = true;
    }
    try T.expect(fetched_only);
    try T.expectEqual(@as(u32, 1), server.requests.load(.acquire));
}
```

- [ ] **Step 8: Run them to verify they fail**

Run: `zig build test -Dtest-filter="ML R" --summary failures`
Expected: FAIL to compile: `unable to load '…/src/ui/copilot_list_ui.zig'`, `no field named 'copilot_deadline_ms'` and `no field or member function named 'waitCopilotList'`.

- [ ] **Step 9: The UI's side of the list**

Create `src/ui/copilot_list_ui.zig`:

```zig
//! ML R10, R11: the terminal UI's side of Copilot's model list (`runtime.copilot_list`). It
//! starts the list once loading is done, and looks at it on every loop iteration: the runtime
//! keeps the state, so a wake that came early is never lost. Here, not in `run.zig` and
//! `app.zig`, which are near the file size cap.
const std = @import("std");
const runtime = @import("../runtime/runtime.zig");
const gateway = @import("../gateway/gateway.zig");
const commands = @import("commands.zig");
const picker = @import("picker.zig");
const run = @import("run.zig");
const App = @import("app.zig").App;
const Ui = run.Ui;

/// R11: the dim line when the list could not be had.
pub const note_fmt = "could not get your Copilot model list ({s}); /model shows cx's built-in Copilot models";

/// What the UI keeps of the list (`Ui.copilot`).
pub const State = struct {
    /// The list was acted on (taken in, noted, or there was none): nothing more to do.
    settled: bool = false,
    /// Holds `app.catalog` once Copilot's rows are merged in. Freed by `deinit`, after the `App`.
    arena: ?std.heap.ArenaAllocator = null,
};

/// R8: right after loading. No I/O: the credential check runs on the list's own task. The wake is
/// MCP's (`Ui.wake` on the terminal); `shutdownServers` clears it before the terminal closes.
pub fn startCopilotList(ui: *Ui) void {
    const rt = ui.rt orelse return;
    rt.startCopilotList(.{ .ctx = &ui.tty, .f = Ui.wake });
}

/// R10, R11: on every loop iteration once loaded. The first time the list is in, `/model` gets
/// Copilot's rows, also a model list that is open; the first time it failed, one dim line.
pub fn pollCopilotList(ui: *Ui) !void {
    if (ui.copilot.settled) return;
    const rt = ui.rt orelse return;
    switch (rt.copilotList()) {
        .pending => {},
        .none => ui.copilot.settled = true,
        .failed => |reason| {
            ui.copilot.settled = true;
            try ui.app.noteFmt(note_fmt, .{reason}, .{ .fg = .gray });
        },
        .ready => |entries| {
            ui.copilot.settled = true;
            const base = ui.app.catalog orelse return;
            var arena = std.heap.ArenaAllocator.init(ui.o.gpa);
            // The config part again, from the config alone: no second credential check.
            const merged = mergeCopilot(arena.allocator(), base, entries, rt) catch |e| {
                arena.deinit();
                return e;
            };
            ui.copilot.arena = arena;
            ui.app.catalog = merged;
            ui.app.copilot = entries;
            try rebuildPicker(&ui.app);
        },
    }
}

fn mergeCopilot(a: std.mem.Allocator, base: []const []const u8, entries: []const gateway.copilot_models.Entry, rt: *const runtime.Runtime) error{OutOfMemory}![]const []const u8 {
    return runtime.model_list.withCopilot(a, base, entries, try runtime.model_list.configRefs(a, &rt.cfg));
}

/// Frees what `pollCopilotList` made; after `app.deinit`.
pub fn deinit(ui: *Ui) void {
    if (ui.copilot.arena) |*a| a.deinit();
    ui.copilot.arena = null;
}

/// R10: an open model list gets the new rows, with its filter, and its chosen row by label
/// (else the first).
fn rebuildPicker(app: *App) !void {
    const l = if (app.list) |*l| l else return;
    if (l.of != .models) return;
    var arena = std.heap.ArenaAllocator.init(app.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const items = try commands.modelItems(a, app.model, app.catalog, app.copilot);
    var p = try picker.Picker.init(app.gpa, l.picker.title, items);
    errdefer p.deinit();
    const chosen = if (l.picker.selectedLabel()) |s| try a.dupe(u8, s) else null;
    try p.setFilter(l.picker.filter.items);
    if (chosen) |c| p.selectLabel(c);
    l.picker.deinit();
    l.picker = p;
    // Another row may be the chosen one now (as after a resize).
    l.seen = false;
}
```

In `src/ui/run.zig`:

- after `const bridge = @import("bridge.zig");` add `const copilot_list_ui = @import("copilot_list_ui.zig");`
- in `Ui`, after `loaded: bool = false,` add:

```zig
    /// ML R10, R11: what the UI did with Copilot's model list.
    copilot: copilot_list_ui.State = .{},
```

- in `Ui.main`'s loop, replace

```zig
            if (!ui.loaded and ui.load.done.load(.acquire)) try ui.finishLoading();
```

with

```zig
            if (!ui.loaded and ui.load.done.load(.acquire)) try ui.finishLoading();
            // ML R10, R11: reads the list's state under its lock; no I/O.
            if (ui.loaded) try copilot_list_ui.pollCopilotList(ui);
```

- at the end of `Ui.finishLoading`, replace

```zig
        try ui.app.loaded(l.model, ui.now());
        ui.startWalk();
    }
```

with

```zig
        try ui.app.loaded(l.model, ui.now());
        // ML R8: once loading is done; it does no I/O here. Then a first look (R10, R11).
        copilot_list_ui.startCopilotList(ui);
        try copilot_list_ui.pollCopilotList(ui);
        ui.startWalk();
    }
```

- in `Ui.leave`, replace

```zig
        if (ui.bridge) |*b| b.deinit();
        ui.app.deinit();
```

with

```zig
        if (ui.bridge) |*b| b.deinit();
        ui.app.deinit();
        copilot_list_ui.deinit(ui);
```

In `src/ui/test_ui.zig`:

- after `const bridge = @import("bridge.zig");` add `const copilot_list_ui = @import("copilot_list_ui.zig");`
- in `TestUi.Extra`, after `session_model: ?[]const u8 = null,` add:

```zig
        /// ML R11: the Copilot list's deadline, set before loading ends starts the list.
        copilot_deadline_ms: ?u32 = null,
```

- in `initExtra`, replace

```zig
        run.Load.task(&t.ui.load);
        try t.ui.finishLoading();
```

with

```zig
        run.Load.task(&t.ui.load);
        if (extra.copilot_deadline_ms) |ms| if (t.ui.load.rt) |rt| {
            rt.copilot.deadline_ms = ms;
        };
        try t.ui.finishLoading();
```

  and after `t.ui.walk_grace_ms = 60_000;` add:

```zig
        // The same for the Copilot list's request (ML R12): `leave` would end the test program.
        t.ui.rt.?.copilot.stop_wait_ms = 60_000;
```

- after `TestUi.end`, add:

```zig
    /// ML R10, R11: waits (at most `ms`) until the Copilot list is no longer pending, then lets
    /// the UI look at it, as the loop would.
    pub fn waitCopilotList(t: *TestUi, ms: i64) !void {
        const io = std.testing.io;
        const rt = t.ui.rt.?;
        const until = std.Io.Timestamp.now(io, .awake).toMilliseconds() + ms;
        while (rt.copilotList() == .pending) {
            if (std.Io.Timestamp.now(io, .awake).toMilliseconds() >= until) return error.CopilotListPending;
            try io.sleep(.fromMilliseconds(5), .awake);
        }
        try copilot_list_ui.pollCopilotList(&t.ui);
    }
```

In `src/acp/sessions.zig` `Sessions.startProject`, replace

```zig
        try rt.startMcp();
        mcpEvents(rt, x.o.diag);
```

with

```zig
        try rt.startMcp();
        mcpEvents(rt, x.o.diag);
        // ML R8: once the runtime has started. No I/O here, so the server mutex may be held;
        // `catalog` reads the result at the next sweep.
        if (x.copilot_stop_wait_ms) |ms| rt.copilot.stop_wait_ms = ms;
        rt.startCopilotList(null);
```

In `Sessions`, after `on_sweep: ?*const fn (*Sessions) void = null,` add:

```zig
    /// Test only: `rt.copilot.stop_wait_ms` for each project's runtime (ML R12). The ACP test
    /// homes raise it, as `TestUi` does: on a loaded machine the Copilot task may not have
    /// finished its credential check within 250 ms of `Project.close`, which would then leave
    /// the project (`leaked()`) and the testing allocator would report it.
    copilot_stop_wait_ms: ?u32 = null,
```

In the tests of `src/acp/sessions.zig`, in `Home.init`, after

```zig
        h.s = .init(.{ .gpa = T.allocator, .io = io, .env = &h.env, .diag = &h.diag, .model = o.model, .mode = o.mode });
```

add

```zig
        h.s.copilot_stop_wait_ms = 60_000;
```

In the tests of `src/acp/dispatch.zig`, in `Live.initWith`, after

```zig
        l.x.init(gpa, T.io, &l.env, &l.out.writer, &l.err.writer, .{ .version = "1" });
```

add

```zig
        l.x.sessions.copilot_stop_wait_ms = 60_000; // as `Home.init` in sessions.zig
```

- [ ] **Step 10: Run the tests to verify they pass**

Run: `zig build test -Dtest-filter="ML R" --summary failures`
Expected: PASS, including the four TestUi tests and the ACP test.
Run: `zig build test -Dtest-filter="M3c R9" --summary failures`
Expected: PASS, sweep counts unchanged (R2): no ACP test home has a Copilot credential, so the list ends with `none`.
Run: `zig build test -Dtest-filter="R27" --summary failures`
Expected: PASS.
Run: `wc -l src/ui/run.zig src/ui/app.zig src/ui/test_ui.zig src/acp/sessions.zig src/acp/dispatch.zig src/ui/copilot_list_ui.zig src/ui/copilot_list_test.zig`
Expected: `run.zig` about 1,155, `app.zig` about 1,335, `sessions.zig` about 910, `dispatch.zig` about 1,071; all under 1,500.

- [ ] **Step 11: Run the whole check**

Run: `timeout 2400 task ci`
Expected: exit 0. Every `TestUi` and ACP test now starts the list; without a Copilot credential it ends after the credential check, before `leave`.

- [ ] **Step 12: Commit**

```bash
git add src/runtime/model_list.zig src/runtime/copilot_list_test.zig src/ui/copilot_list_ui.zig src/ui/copilot_list_test.zig src/ui/commands.zig src/ui/picker.zig src/ui/app.zig src/ui/run.zig src/ui/test_ui.zig src/ui/ui.zig src/acp/sessions.zig src/acp/dispatch.zig
git commit -m "feat(ui, acp): Copilot's own models replace the built-in Copilot rows in both model lists (ML R8, R10, R11)

Claude-Session: https://claude.ai/code/session_013kg9L3isTJdk8x68gw6yuv"
```

---

### Task 7: The live check of Copilot's reply, and the docs

**Implements:** R7 (Copilot), Acceptance "Live"

**Files:**
- Modify: `tests/smoke/smoke.zig` — new `test "smoke: copilot model list (ML R7)"` with `Lines`, `builtinCopilot`, `modelValues`, `copilotRows`, `sameList`
- Create: `src/gateway/model_table.zig` — `Model` and `table`, moved from `src/gateway/models.zig`; imports nothing
- Modify: `src/gateway/models.zig` — `Model` and `table` become re-exports of `model_table.zig`
- Modify: `build.zig` — the `smoke` step: the smoke module imports `src/gateway/model_table.zig` as `cx_models`
- Modify: `docs/smoke.md` — section "ChatGPT and Copilot (sign-in)": new subsection "Copilot's model list" at its end, before `## Google Cloud (Vertex AI)`
- Modify: `docs/providers.md` — section "Copilot": a paragraph after "Which models work depends on your Copilot plan and its policies."
- Modify: `docs/ui.md` — section "Commands": a paragraph before "Costs are estimates from list prices that are part of cx."
- Test: `tests/smoke/smoke.zig` (run only by the user, with `CX_SMOKE_COPILOT=1 task smoke`)

**Interfaces:**
- Consumes:
  - `tests/e2e/harness.zig`: `H.Project.initLive(extra_config: ?[]const u8) !*Project` (puts `CX_CONFIG_CONTENT`; temp `CX_HOME`, `CX_NO_KEYCHAIN=1`), fields `p.io`, `p.arena`, `p.repo`, `p.bin`, `p.env`, `H.stopBounded(child: *std.process.Child, timeout_ms: i64) void`.
  - `std.process.spawn(io, .{ .argv, .cwd = .{ .path = … }, .environ_map, .stdin = .pipe, .stdout = .pipe, .stderr = .ignore })`; `File.writeStreamingAll(io, bytes)`; `std.posix.poll`, `std.posix.read` (as `Client.next` in `tests/e2e/acp.zig`).
  - `cx acp`: `initialize` with `{"protocolVersion":1,"clientCapabilities":{}}`; `session/new` with `{"cwd":…,"mcpServers":[]}` answers `result.configOptions[]`, the one with `"id":"model"` holding `options[].value` = `withCurrent(model, catalog)` (`src/acp/wire.zig` `configOptions`).
  - `src/gateway/models.zig`'s `Model` and `table` as they are after Task 3 (the file then also imports `../shared/shared.zig`, so it cannot be a module root of its own: Zig rejects an import outside the module path).
- Produces: `src/gateway/model_table.zig` with `pub const Model` and `pub const table` (no imports); `gateway.models.Model` and `gateway.models.table` stay, as aliases of them, so no caller changes; `CX_SMOKE_COPILOT=1 task smoke` runs `smoke: copilot model list (ML R7)`; the doc paragraphs.

- [ ] **Step 1: Move the table into a file of its own, and write the smoke test**

Create `src/gateway/model_table.zig` with the header

```zig
//! ML (Live): cx's built-in model table, in a file that imports nothing, so the smoke test can
//! make it a module of its own (`cx_models` in `build.zig`). `models.zig` re-exports it.
```

followed by the lines of `src/gateway/models.zig` from `pub const Model = struct {` down to and including the `};` that closes `pub const table = [_]Model{`, the table's doc comment with them, moved unchanged (cut from `models.zig`). In `src/gateway/models.zig`, in their place, put:

```zig
const model_table = @import("model_table.zig");

pub const Model = model_table.Model;
/// Built-in table (`model_table.zig`); updated only by releases.
pub const table = model_table.table;
```

`lookup`, `splitRef`, Task 3's `canonicalRef` and every caller of `gateway.models.Model` and `gateway.models.table` stay as they are: the aliases are the same declarations.

Run: `grep -c "@import" src/gateway/model_table.zig`
Expected: `0`.

In `build.zig`, in the smoke step, after

```zig
        const smoke_mod = b.createModule(.{ .root_source_file = b.path("tests/smoke_root.zig"), .target = target, .optimize = optimize });
```

add

```zig
        // ML: the Copilot model-list check compares against cx's built-in rows. `model_table.zig`
        // imports nothing, so it can be a module of its own here (`models.zig` cannot: it
        // imports `../shared/shared.zig`).
        smoke_mod.addImport("cx_models", b.createModule(.{ .root_source_file = b.path("src/gateway/model_table.zig"), .target = target, .optimize = optimize }));
```

Append to `tests/smoke/smoke.zig`:

```zig
const cx_models = @import("cx_models");

/// `cx acp` over pipes: lines out, JSON lines in.
const Lines = struct {
    child: *std.process.Child,
    a: std.mem.Allocator,
    buf: std.ArrayList(u8) = .empty,

    fn send(l: *Lines, line: []const u8) !void {
        try l.child.stdin.?.writeStreamingAll(std.testing.io, line);
        try l.child.stdin.?.writeStreamingAll(std.testing.io, "\n");
    }

    /// The response to `id`; notifications and cx's own requests are skipped.
    fn response(l: *Lines, id: i64, timeout_ms: i64) !std.json.ObjectMap {
        const io = std.testing.io;
        const deadline = std.Io.Timestamp.now(io, .awake).toMilliseconds() + timeout_ms;
        while (true) {
            if (std.mem.indexOfScalar(u8, l.buf.items, '\n')) |nl| {
                const line = try l.a.dupe(u8, l.buf.items[0..nl]);
                const rest = l.buf.items.len - nl - 1;
                std.mem.copyForwards(u8, l.buf.items[0..rest], l.buf.items[nl + 1 ..]);
                l.buf.shrinkRetainingCapacity(rest);
                const v = std.json.parseFromSliceLeaky(std.json.Value, l.a, line, .{}) catch return error.NotJson;
                if (v != .object) return error.NotJson;
                if (v.object.get("method") != null) continue;
                const got = v.object.get("id") orelse continue;
                if (got == .integer and got.integer == id) return v.object;
                continue;
            }
            const left = deadline - std.Io.Timestamp.now(io, .awake).toMilliseconds();
            if (left <= 0) return error.Timeout;
            var fds = [_]std.posix.pollfd{.{ .fd = l.child.stdout.?.handle, .events = std.posix.POLL.IN, .revents = 0 }};
            if (try std.posix.poll(&fds, @intCast(left)) == 0) return error.Timeout;
            var chunk: [65536]u8 = undefined;
            const n = try std.posix.read(l.child.stdout.?.handle, &chunk);
            if (n == 0) return error.EndOfStream;
            try l.buf.appendSlice(l.a, chunk[0..n]);
        }
    }
};

/// cx's built-in `copilot/` rows in table order, without `current`.
fn builtinCopilot(a: std.mem.Allocator, current: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (cx_models.table) |m| {
        if (!std.mem.eql(u8, m.provider, "copilot")) continue;
        const ref = try std.fmt.allocPrint(a, "copilot/{s}", .{m.id});
        if (!std.mem.eql(u8, ref, current)) try out.append(a, ref);
    }
    return out.items;
}

/// The model option's values of a `session/new` response; null for an error response.
fn modelValues(a: std.mem.Allocator, r: std.json.ObjectMap) !?[]const []const u8 {
    const result = r.get("result") orelse return null;
    if (result != .object) return null;
    const opts = result.object.get("configOptions") orelse return null;
    for (opts.array.items) |o| {
        if (!std.mem.eql(u8, o.object.get("id").?.string, "model")) continue;
        var out: std.ArrayList([]const u8) = .empty;
        for (o.object.get("options").?.array.items) |c| try out.append(a, c.object.get("value").?.string);
        return out.items;
    }
    return null;
}

/// The `copilot/` rows after the first value, which is the current model.
fn copilotRows(a: std.mem.Allocator, values: []const []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    if (values.len == 0) return out.items;
    for (values[1..]) |v| if (std.mem.startsWith(u8, v, "copilot/")) try out.append(a, v);
    return out.items;
}

fn sameList(x: []const []const u8, y: []const []const u8) bool {
    if (x.len != y.len) return false;
    for (x, y) |p, q| if (!std.mem.eql(u8, p, q)) return false;
    return true;
}

// ML (Live): the editor's model list takes in GitHub's reply to `GET /models`, which confirms
// the field names cx reads. It fails only if the reply never comes in 15 s, or if GitHub's list
// is exactly cx's table (docs/smoke.md says so).
test "smoke: copilot model list (ML R7)" {
    const env_flag = std.testing.environ.getPosix("CX_SMOKE_COPILOT") orelse return error.SkipZigTest;
    if (!std.mem.eql(u8, env_flag, "1")) return error.SkipZigTest;
    const home = std.testing.environ.getPosix("CX_SMOKE_HOME") orelse "";
    if (!std.fs.path.isAbsolute(home)) {
        std.debug.print("smoke copilot model list: set CX_SMOKE_HOME to an absolute path; see docs/smoke.md\n", .{});
        return error.SmokeNotConfigured;
    }
    const current = "copilot/gpt-4.1";
    const p = try H.Project.initLive("{\"model\":\"" ++ current ++ "\"}");
    defer p.deinit();
    try p.env.put("CX_HOME", home);
    const a = p.arena.allocator();
    const io = p.io;
    var child = try std.process.spawn(io, .{
        .argv = &.{ p.bin, "acp" },
        .cwd = .{ .path = p.repo },
        .environ_map = &p.env,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = .ignore,
    });
    defer {
        if (child.stdin) |f| {
            f.close(io);
            child.stdin = null;
        }
        H.stopBounded(&child, 5_000);
    }
    var lines: Lines = .{ .child = &child, .a = a };
    try lines.send("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":1,\"clientCapabilities\":{}}}");
    _ = try lines.response(1, 20_000);
    const builtin = try builtinCopilot(a, current);
    const params = try std.fmt.allocPrint(a, "{{\"cwd\":{f},\"mcpServers\":[]}}", .{std.json.fmt(p.repo, .{})});
    const t0 = std.Io.Timestamp.now(io, .awake).toMilliseconds();
    var id: i64 = 2;
    while (true) : (id += 1) {
        try lines.send(try std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"session/new\",\"params\":{s}}}", .{ id, params }));
        const values = (try modelValues(a, try lines.response(id, 20_000))) orelse {
            std.debug.print("smoke copilot model list: session/new failed (output withheld)\n", .{});
            return error.SmokeFailed;
        };
        if (!sameList(try copilotRows(a, values), builtin)) return;
        if (std.Io.Timestamp.now(io, .awake).toMilliseconds() - t0 >= 15_000) {
            std.debug.print("smoke copilot model list: after 15 s the editor's list still has cx's built-in Copilot rows; see docs/smoke.md\n", .{});
            return error.SmokeFailed;
        }
        try io.sleep(.fromSeconds(1), .awake);
    }
}
```

- [ ] **Step 2: Check that it builds and is skipped without its flag**

This builds the smoke tests and runs them with no `CX_SMOKE_*` variable at all (`env -i`), so every test returns `SkipZigTest` before it starts cx or reaches a provider. It is not `task smoke` with a flag, which only the user runs.

Run: `task build && env -i PATH="$PATH" HOME="$HOME" CX_BIN="$PWD/zig-out/bin/cx" zig build smoke --summary all`
Expected: exit 0; the summary shows every smoke test skipped, `smoke: copilot model list (ML R7)` among them.
Run: `grep -n "smoke" Taskfile.yml`
Expected: only the `smoke:` task names `zig build smoke`; `ci:` does not run it.

- [ ] **Step 3: Write the docs**

In `docs/smoke.md`, at the end of section `## ChatGPT and Copilot (sign-in)`, right before the line `## Google Cloud (Vertex AI)` (so the section's own paragraphs, from "If a test fails, rerun" to the one on `$CX_SMOKE_HOME/auth.json`, stay above the new subsection), add (with one blank line before the heading that follows):

````markdown
### Copilot's model list

`CX_SMOKE_COPILOT=1` also runs `smoke: copilot model list (ML R7)`. It starts `cx acp` on the same home, with `{"model":"copilot/gpt-4.1"}` in `CX_CONFIG_CONTENT`, and sends `initialize`. Then it sends `session/new` once a second, for at most 15 seconds, until the Copilot rows of the editor's model list differ from cx's built-in `copilot/` rows, in which models they are or in their order. That shows that cx read GitHub's answer to `GET https://api.githubcopilot.com/models`, so the field names cx reads are still GitHub's. It fails when no answer is taken in within 15 seconds, and also when GitHub's list is exactly cx's table, which is unlikely.

If it fails, open the terminal UI on the same home. When the list could not be read, a dim line says why:

```sh
CX_HOME=${CX_SMOKE_HOME:?} CX_NO_KEYCHAIN=1 zig-out/bin/cx --model copilot/gpt-4.1
```
````

In `docs/providers.md`, section `## Copilot`, after `Which models work depends on your Copilot plan and its policies.` add:

```markdown
cx asks GitHub which models your account can use. In the terminal it asks once loading is done; in an editor, once the project's runtime has started. It sends one `GET https://api.githubcopilot.com/models` per run (to `provider.copilot.baseURL` when you set one), in the background, with your Copilot sign-in, and only when you are signed in. Nothing waits for it: you can send a message before it answers. When it answers, `/model` and the editor's model list show those models in GitHub's order, in place of cx's built-in `copilot/` rows, with the context window GitHub reports. The models you list under `provider.copilot.models` still follow. cx keeps only chat models that the model picker and your policies enable, at most 512. If the request fails, takes more than 10 seconds, or lists no models, the built-in rows stay, and the terminal prints one dim line: `could not get your Copilot model list (<reason>); /model shows cx's built-in Copilot models`. The reason is `HTTP <status>`, `timed out`, `no models`, `reply too large` (over 1 MiB) or an error name. A model that GitHub lists and cx's table does not still gets at most 8,192 output tokens, as any model outside the table.
```

In `docs/ui.md`, section `## Commands`, before `Costs are estimates from list prices that are part of cx.` add:

```markdown
With a Copilot sign-in, the `/model` list changes once GitHub has said which Copilot models your account can use. A list that is open then is rebuilt in place and keeps what you typed. If GitHub does not answer, a dim line says why, and the list keeps cx's built-in Copilot models. See [Providers](providers.md#copilot).
```

- [ ] **Step 4: Check the docs**

Run: `grep -n "asks GitHub which models your account can use" docs/providers.md`
Expected: one line.
Run: `grep -n "could not get your Copilot model list (<reason>)" docs/providers.md`
Expected: one line.
Run: `grep -n "the \`/model\` list changes once GitHub has said" docs/ui.md`
Expected: one line.
Run: `grep -n "### Copilot's model list" docs/smoke.md`
Expected: one line.

- [ ] **Step 5: Run the whole check**

Run: `timeout 2400 task ci`
Expected: exit 0 (the smoke tests are not part of it).

- [ ] **Step 6: Commit**

```bash
git add src/gateway/model_table.zig src/gateway/models.zig tests/smoke/smoke.zig build.zig docs/smoke.md docs/providers.md docs/ui.md
git commit -m "test(smoke), docs: a live check of Copilot's model list; how the list is fetched and what a failure shows (ML R7)

Claude-Session: https://claude.ai/code/session_013kg9L3isTJdk8x68gw6yuv"
```
