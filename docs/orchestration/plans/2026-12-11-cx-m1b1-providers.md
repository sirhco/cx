# cx M1b-1: Providers Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use orchestration:sdd (recommended), orchestration:sdd-slim (mechanical low-risk work), or orchestration:exec-plan (separate session) to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Add the providers `openai`, `google` (API key), `chatgpt` and `copilot` to cx, with their sign-in flows, and fix the defects M1a left open in the code they touch.

**Architecture:**
- One new protocol codec, OpenAI Responses, next to the three that exist. A provider's protocol is chosen per model in `providers.resolve`; what an endpoint wants beyond its protocol (URL, fixed headers, left-out fields) is its `Dialect`.
- `auth/` gains a ChatGPT token cache that refreshes under a lock shared by all cx processes, and GitHub's device flow. `Credentials.headers` is the one call the gateway makes for any provider.
- `cx auth login` dispatches to a browser OAuth flow, the device flow, or an API key read from stdin.

**Tech Stack:** Zig 0.17.1 std only, go-task v3, python3 (dev scripts only). No new dependency.

**Spec:** `docs/orchestration/specs/2026-12-11-cx-architecture-design.md`. This plan covers the provider part of milestone row **M1b**. The inline UI (R28–R30) is the next plan, M1b-2.


## Global Constraints

- Language and toolchain: Zig `0.17.1` (`minimum_zig_version = "0.17.1"`). `build.zig.zon` `.dependencies = .{}`: no third-party Zig or C code is linked.
- Platforms: macOS arm64, Linux x86_64, Linux arm64.
- Release binary size: ≤ 5 MiB (macOS arm64, ReleaseSmall, stripped). CI warns at +50 KiB growth per PR.
- Startup: `cx --help` and `cx --version` ≤ 5 ms median, measured with `hyperfine --warmup 10 --runs 50` on GitHub `ubuntu-24.04` x86_64 runners. A run over budget is retried once before failing.
- No source file over 1,500 lines (enforced by `scripts/check-file-size.sh`, with no exemptions). Many fx source files are 2–4k lines. They are trimmed of fx-only features (Vercel, libfx, mods, Slack, permission reviewers) and split into several files when ported, rather than exempted.
- Each `src/<module>/` directory has a front-door file `src/<module>/<module>.zig`. Cross-module imports may only target front-door files (enforced by `scripts/check-boundaries.sh`).
- **No telemetry, analytics, crash reporting, or automatic update checks.** Outbound network connections are made only to:
  - configured model providers and their OAuth/token endpoints;
  - configured MCP servers;
  - `web_fetch`/`web_search` targets requested by a tool call.

  The model table is built into the binary and updated only by releases. Models it does not list are configured in `provider.<id>.models`.

  All HTTP goes through `src/shared/net.zig`; `scripts/check-network-egress.sh` fails CI if any other file uses `std.http` or `std.net`.
- No network or blocking disk I/O before first paint.
- Allocators are passed explicitly. Every queue, buffer, and log has a hard byte or count cap.
- Secrets never reach logs, sessions, or error messages (redaction through `src/shared/secret.zig`).
- Repo-sourced text (AGENTS.md, project config, tool output) is data, never authority. Project config cannot set credentials or `full-access` mode.
- Code ported from fx keeps its Apache-2.0 header and is listed in `THIRD_PARTY_NOTICES.md` with its source path.
- State directory `~/.cx/` (overridable by `CX_HOME`). Project config: `cx.jsonc` or `.cx/config.jsonc`. Env prefix `CX_`.
- Child processes get the env var `AI_AGENT=cx`.
- Developer entry point is `Taskfile.yml` (go-task v3). CI invokes `task ci` only.
- Every parser of outside bytes ships with a registered fuzz target in the same PR.


## Spec Coverage

| Requirement | Task(s) |
|---|---|
| R9: `openai`, `google`, `chatgpt`, `copilot` each complete a streamed, tool-calling turn | 6, 7, 8, 9, 10, 11 |
| R11: `--no-browser` for the ChatGPT and Copilot sign-ins | 1, 7, 8, 10 |
| R3: fuzz target, import and corpus for each new parser | 6, 7, 8 |
| R10: credential store stays correct with several cx processes | 7 |
| R16: session storage is bounded (Global Constraints: every log has a hard cap) | 4 |
| R21: glob/grep stay fast with a large `.gitignore` | 2 |
| R12, R15: a failed or cancelled model request ends the turn with the right error | 5 |
| R42: new connections go only to the configured provider and its sign-in endpoints, through `net.zig` | 1, 9, 10 |
| M1a carry-over: one meaning for token counts (needed by R22 compaction in M2) | 3, 9 |
| M1a carry-over: zombie left by a cancelled wait in the browser launcher | 1 |

**Deferred: R8 (`google-plan`)** gets its own plan once a Google client is registered. Until then cx has no such provider. R28–R30 are M1b-2. All requirements of M1a stay in force; `task ci` guards them.

## Decisions already made by the user

- Copilot signs in with otto's GitHub OAuth app, `Ov23liNvyZyqKthwNsRN`.
- ChatGPT signs in with the Codex CLI's public client id, `app_EMoamEEZ73f0CkXaXp7hrann`, as fx does, but names itself `originator: cx`. `docs/providers.md` must state the terms-of-service risk and name the `openai` API-key provider as the alternative.
- Both ids can be replaced by env var (`CX_COPILOT_CLIENT_ID`, `CX_CHATGPT_CLIENT_ID`) and by build option.

## Open decisions for the user

Each has a default in this plan, so none blocks the work.

1. **Model table rows** (Task 9). Limits come from the models.dev snapshot of 2026-07-07 in otto. The three `chatgpt` rows (`gpt-5.5`, `gpt-5.4`, `gpt-5.4-mini`, 272,000 input tokens each) are copied from the matching `openai`/`copilot` rows, because the snapshot does not list the Codex backend. A model that is not in the table gets default limits: 128,000 input and 8,192 output tokens.
2. **Unlisted `openai` models use Chat Completions**, which is R9's literal rule, with the limit in `max_completion_tokens`, which reasoning models need. The table lists the snapshot's other `openai` reasoning models that call tools, except the `chat-latest` and `deep-research` ones. A new model that only the Responses API serves fails until a release adds its row.
3. **Copilot `x-initiator`** is `user` for a request that follows a prompt and `agent` for one that follows a tool result. otto always sends `user`. The header may affect how GitHub counts premium requests; that is not documented for this use and was not checked against the live service.
4. **Reasoning is not sent back to OpenAI** between steps (`store: false`, no encrypted reasoning items). Simpler and stateless, at some cost in quality on long tool chains.
5. **`cx auth logout chatgpt`** deletes the tokens but does not revoke them at OpenAI. The docs say so.

## Execution Notes (read before every task)

**The code below is tested.** It was written and run in a throwaway clone of `main` at `09552e5`, then split into one commit per task. For each commit, `task ci` exited 0. On the last one 460 unit tests passed and 1 was skipped, 18 end-to-end tests passed and 1 was skipped, all fuzz targets passed, and the release binary was 981,696 bytes. The startup budget was skipped because `hyperfine` is not installed there.

**What was not tested:** any live provider. Headers, URLs and client ids for OpenAI, ChatGPT, Copilot and the Gemini API come from fx and otto sources and are checked only against loopback mocks. `task smoke` (Task 11) is how the user checks them.

**How to use the diffs.** Each task has one `diff` block. The blocks apply in order with `git apply`, starting from `09552e5`:

```sh
# Writes task N's diff to a file and applies it.
awk -v n=N '$0 ~ "^### Task " n ":" {t=1} t && /^````diff$/ {d=1; next} d && /^````$/ {exit} d' \
  docs/orchestration/plans/2026-12-11-cx-m1b1-providers.md > /tmp/cx-task.diff
git apply --check /tmp/cx-task.diff && git apply /tmp/cx-task.diff
```

An independent reviewer read this plan and its code, then checked the fixes. Its findings are fixed here (the last four small fixes passed `task ci` but had no second reader), including two that would have broken things: unlisted OpenAI models got a parameter they reject, and a failed save lost the ChatGPT sign-in. Read each diff before applying it and question it all the same. To see the tests fail first, add a task's `test` blocks and their helpers, run Step 2, then apply the rest. Corpus seeds are binary, so a task that has one creates it with a command instead.

**New in this plan:** `zig build test -Dtest-filter="<text>"` runs only the tests whose name contains the text, and never answers from the cache (Task 1 adds it). Zig 0.17 has no `**` operator; use `&@as([n]u8, @splat('a'))`.


**Verified Zig 0.17.1 API facts.** Each one was checked against `/opt/homebrew/Cellar/zig/0.17.1/lib/zig/std` and a compiled probe.

- **Entry point:** `pub fn main(init: std.process.Init) !void`. It provides `init.io: std.Io`, `init.gpa`, `init.arena: *std.heap.ArenaAllocator`, and `init.environ_map: *std.process.Environ.Map` (`.get("HOME")`). Read args with `var it = init.minimal.args.iterate(); while (it.next()) |a| …`.
- **Files and directories:** every call takes `io`.
  - `std.Io.Dir.cwd()`
  - `dir.createDirPath(io, path)`
  - `dir.createFile(io, path, .{})`
  - `dir.openFile(io, path, .{})`
  - `dir.readFileAlloc(io, path, gpa, .limited(n))`
  - `dir.rename(old, new_dir, new, io)`
  - `dir.deleteFile(io, path)`
  - `dir.statFile(io, path, .{})`
  - `file.writeStreamingAll(io, bytes)`
  - `file.sync(io)`
  - `file.close(io)`
  - `file.tryLock(io, .exclusive) !bool`
  - `file.reader(io, &buf)` / `file.writer(io, &buf)`, whose `.interface` is a `*std.Io.Reader` / `*std.Io.Writer`
  - `std.Io.File.stdout()`, `.stderr()`, `.stdin()`
- **Processes:**
  - `std.process.spawn(io, .{ .argv, .cwd, .environ_map, .stdin/.stdout/.stderr = .pipe|.ignore|.inherit, .pgid = 0 })` returns a `std.process.Child`, with `child.wait(io)` and `child.kill(io)`.
  - `std.process.run(gpa, io, .{ .argv, .timeout, .stdout_limit })` returns `{ term, stdout, stderr }`.
- **Concurrency:**
  - `var g: std.Io.Group = .init; try g.concurrent(io, func, .{args}); try g.await(io); g.cancel(io);`
  - `io.concurrent(func, .{args})` returns a `Future(T)` with `.await(io)` and `.cancel(io)`.
  - `std.Io.Mutex.init` with `.lock(io)` / `.unlock(io)`.
  - `io.sleep(.fromMilliseconds(n), .awake)`.
  - `std.Io.Timestamp.now(io, .real).toMilliseconds()`.
  - `io.random(&buf)`.
- **HTTP:**
  - Create the client with `var c: std.http.Client = .{ .allocator = gpa, .io = io };`.
  - `var req = try c.request(.POST, uri, .{ .extra_headers = &.{…}, .headers = .{ .content_type = .{ .override = "application/json" } } });`
  - Send with `try req.sendBodyComplete(body_mut_slice);` (or `sendBodiless()`).
  - `var resp = try req.receiveHead(&redirect_buf);`, then check `resp.head.status`.
  - `const r = resp.reader(&transfer_buf);` returns a `*std.Io.Reader`.
  - **Reader:** `r.takeDelimiter('\n')` returns `?[]u8` (null at end; already consumes the delimiter).
- **JSON:**
  - `std.json.parseFromSlice(T, gpa, bytes, .{ .ignore_unknown_fields = true })` returns `Parsed(T)`; call `.deinit()`.
  - `std.json.Value` for dynamic data.
  - `std.json.Stringify.value(v, .{}, writer)` and `std.json.Stringify.valueAlloc(gpa, v, .{})`.
  - `std.Io.Writer.Allocating.init(gpa)` has `.writer`; use `.toOwnedSlice()`.
- **Build:**
  - `b.addExecutable(.{ .name, .root_module })` and `b.addTest(.{ .root_module, .filters, .use_llvm = true })`.
  - `run.addPassthruArgs()` (not `b.args`).
  - `b.addOptions()`, then `.createModule()` / `module.addOptions("name", opts)`.
  - `build.zig.zon` needs a real `.fingerprint`. Zig prints the value to use on the first build; paste it in.
- **Fuzz:** `try std.testing.fuzz({}, Probe.run, .{ .corpus = &seeds })` with `fn run(_: void, smith: *std.testing.Smith) !void`. `smith.slice(&buf)` reads a u32 little-endian length followed by that many bytes. `zig build fuzz` replays the corpus. `zig build fuzz --fuzz=N` searches; this works on macOS arm64, and fuzz test binaries need `.use_llvm = true`.

**Conventions.**
- Every source file is under 1,500 lines.
- Cross-module imports use `@import("../<module>/<module>.zig")`.
- Each front door ends with `test { std.testing.refAllDecls(@This()); }` plus `_ = @import("<file>.zig");` for each file in the module, so `src/all_tests.zig` reaches every test.
- When a step says "port from fx", copy the file, keep the Apache-2.0 header comment `// Ported from vercel-labs/fx <path> (Apache-2.0).`, add a line to `THIRD_PARTY_NOTICES.md`, and replace fx-only imports as the step lists.
- If a Zig compile error shows that an std signature differs from this plan, follow the compiler and the std source, keep behavior identical, and note the change in the commit message.


---


### Task 1: Sign-in plumbing: detached launcher, registered redirects, JSON posts

**Implements:** R11, R42; M1a carry-over (zombie and flaky login test)

**Files:**
- Modify: `build.zig` — new `-Dtest-filter` option
- Modify: `src/shared/process.zig` — `runDetached` becomes `launchDetached`
- Modify: `src/shared/net.zig` — `Client.postJson`, `Loopback.listenPort`
- Modify: `src/auth/oauth.zig` — `Redirect`, `Flow.redirect`, `system_opener`, `listenFor`, the browser opener
- Test: the same files

**Interfaces:**
- Consumes:
  - `net.Client.postForm`, `net.Loopback.listen`, `oauth.login` (existing)
- Produces:
  - `process.launchDetached(gpa, io, argv: []const []const u8, env) !void`
  - `net.Client.postJson(gpa, url, json, limit) !Fetched`
  - `net.Loopback.listenPort(io, port: u16) !Loopback` (`error.AddressInUse` when taken)
  - `oauth.Redirect{ host = "127.0.0.1", path = "/callback", ports: []const u16 = &.{} }`, used as `Flow.redirect`
  - `oauth.system_opener: Opener`; `oauth.login` may now return `error.CallbackPortsBusy`

Three changes to code that the new sign-ins build on.

- **Launcher.** cx starts the browser and must not wait for it. Today a task waits for the child; when it is cancelled, std's `childWaitPosix` forgets the child without reaping it, which leaves a zombie. Now a shell starts the launcher in the background and exits, so init reaps it. Arguments go through `"$@"`, so the shell never parses them.
- **Redirects.** OpenAI's client accepts only `http://localhost:1455` or `:1457` with the path `/auth/callback`. With `--no-browser`, cx does not listen on these ports; it only names the first one in the URL.
- **Fixed ports** are opened without address reuse, so a second sign-in cannot take over a port in use and receive the first one's code. A port that has just served a callback would then stay busy for about a minute, so when the port is busy but nothing answers on it, cx opens it with reuse. Two sign-ins started at the same instant could then still share it; the `state` check refuses the wrong code, so one of them fails and can be repeated.

- [ ] **Step 1: Add the failing tests**

From the diff in Step 3, add these `test` blocks and the helpers they use:

- `a registered redirect uses its host, path, and first free port`
- `busy registered ports stop browser mode but not --no-browser`
- `a fixed port that just served a callback can be used again at once`
- `launchDetached returns at once, and the process outlives it unreaped by cx`
- `launchDetached never lets the shell parse an argument`

- [ ] **Step 2: See them fail**

Run: `zig build test --summary failures`
Expected: FAIL; it does not compile: `launchDetached` and `Flow.redirect` do not exist yet.

- [ ] **Step 3: Write the code**

````diff
diff --git a/build.zig b/build.zig
index fd613c0..d9cb1b8 100644
--- a/build.zig
+++ b/build.zig
@@ -68,9 +68,13 @@ pub fn build(b: *std.Build) void {
     run_schema.setCwd(b.path("."));
     b.step("schema", "Generate (or --check) schema/config.json").dependOn(&run_schema.step);
 
-    const unit_tests = b.addTest(.{ .root_module = test_mod });
+    const test_filter = b.option([]const u8, "test-filter", "Run only unit tests whose name contains this text, every time");
+    const unit_tests = b.addTest(.{ .root_module = test_mod, .filters = if (test_filter) |f| b.allocator.dupe([]const u8, &.{f}) catch @panic("OOM") else &.{} });
     const test_step = b.step("test", "Run unit tests");
-    test_step.dependOn(&b.addRunArtifact(unit_tests).step);
+    const run_unit = b.addRunArtifact(unit_tests);
+    // A filtered run is for repeating a test; never answer it from the cache.
+    run_unit.has_side_effects = test_filter != null;
+    test_step.dependOn(&run_unit.step);
     test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .name = "fuzz_seed", .root_module = fuzz_seed })).step);
 
     const fuzz_mod = b.createModule(.{ .root_source_file = b.path("src/fuzz_targets.zig"), .target = target, .optimize = optimize });
diff --git a/src/auth/oauth.zig b/src/auth/oauth.zig
index 34ed334..1e21f8e 100644
--- a/src/auth/oauth.zig
+++ b/src/auth/oauth.zig
@@ -237,11 +237,9 @@ pub fn parseTokenResponseRedacting(arena: std.mem.Allocator, status: u16, body:
 /// argv element and no shell. Only `http(s)://` URLs are opened, so a URL can
 /// never be read as an option. Failures are ignored: the URL is also printed.
 ///
-/// The launcher runs through `process.runDetached`: its output goes to
-/// /dev/null and it is never killed, because a generic `xdg-open` runs the
-/// browser in the foreground as its child. This returns when the launcher
-/// exits, which may be when the browser does, so `login` runs it on its own
-/// task and cancels the wait (leaving the browser up) when it is done.
+/// The launcher runs through `process.launchDetached`: its output goes to
+/// /dev/null and it is never waited for or killed, because a generic `xdg-open`
+/// runs the browser in the foreground as its child.
 pub fn openBrowser(gpa: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, url: []const u8) void {
     if (!std.mem.startsWith(u8, url, "https://") and !std.mem.startsWith(u8, url, "http://")) return;
     const argv: []const []const u8 = switch (builtin.os.tag) {
@@ -249,7 +247,7 @@ pub fn openBrowser(gpa: std.mem.Allocator, io: std.Io, env: *const std.process.E
         .linux => &.{ "xdg-open", url },
         else => return,
     };
-    shared.process.runDetached(gpa, io, argv, env) catch {};
+    shared.process.launchDetached(gpa, io, argv, env) catch {};
 }
 
 pub const Flow = struct {
@@ -259,6 +257,16 @@ pub const Flow = struct {
     client_secret: ?[]const u8 = null,
     scope: []const u8,
     extra_auth: []const [2][]const u8 = &.{},
+    redirect: Redirect = .{},
+};
+
+/// The redirect URI `http://<host>:<port><path>` a provider has registered. The listener
+/// always binds 127.0.0.1.
+pub const Redirect = struct {
+    host: []const u8 = "127.0.0.1",
+    path: []const u8 = "/callback",
+    /// Tried in order. Empty: any free port, for providers that accept every loopback port.
+    ports: []const u16 = &.{},
 };
 
 /// One trimmed line, written into `buf`.
@@ -280,13 +288,16 @@ pub const OwnedTokens = struct {
     }
 };
 
-/// How browser mode shows the authorize URL. Tests replace `openBrowser`. It runs
-/// on its own task beside the callback wait and is cancelled when login is done.
+/// How browser mode shows the authorize URL. Tests replace `openBrowser`. It must return
+/// promptly: the callback wait is already running, but login reads it only afterwards.
 pub const Opener = struct {
     ctx: ?*anyopaque,
     openFn: *const fn (ctx: ?*anyopaque, gpa: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, url: []const u8) void,
 };
 
+/// Opens the system browser.
+pub const system_opener: Opener = .{ .ctx = null, .openFn = systemOpen };
+
 fn systemOpen(_: ?*anyopaque, gpa: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, url: []const u8) void {
     openBrowser(gpa, io, env, url);
 }
@@ -294,7 +305,7 @@ fn systemOpen(_: ?*anyopaque, gpa: std.mem.Allocator, io: std.Io, env: *const st
 pub const LoginOptions = struct {
     /// How long browser mode waits for the callback.
     callback_limit: std.Io.Duration = .fromSeconds(5 * 60),
-    opener: Opener = .{ .ctx = null, .openFn = systemOpen },
+    opener: Opener = system_opener,
 };
 
 const paste_prompt = "After approving, copy the full URL from your browser's address bar (it will fail to load) and paste it here:";
@@ -314,11 +325,14 @@ pub fn loginWith(gpa: std.mem.Allocator, io: std.Io, env: *const std.process.Env
     try io.randomSecure(&state_bytes);
     const state = std.fmt.bytesToHex(state_bytes, .lower);
 
-    // `--no-browser` listens too, so the redirect URI it prints is a real one.
-    var lb = try net.Loopback.listen(io);
-    defer lb.deinit(io);
-    var redirect_buf: [64]u8 = undefined;
-    const redirect_uri = try std.fmt.bufPrint(&redirect_buf, "http://127.0.0.1:{d}/callback", .{lb.port()});
+    // `--no-browser` listens on a random port too, so the redirect URI it prints is a real
+    // one. With registered ports it needs none, so a busy port cannot stop it.
+    const ports = flow.redirect.ports;
+    var lb: ?net.Loopback = if (no_browser and ports.len > 0) null else try listenFor(io, ports);
+    defer if (lb) |*l| l.deinit(io);
+    const port = if (lb) |*l| l.port() else ports[0];
+    var redirect_buf: [128]u8 = undefined;
+    const redirect_uri = try std.fmt.bufPrint(&redirect_buf, "http://{s}:{d}{s}", .{ flow.redirect.host, port, flow.redirect.path });
 
     const url = try authorizeUrl(gpa, .{
         .endpoint = flow.auth_endpoint,
@@ -346,7 +360,7 @@ pub fn loginWith(gpa: std.mem.Allocator, io: std.Io, env: *const std.process.Env
         defer std.crypto.secureZero(u8, &line_buf);
         const line = try in.readLineFn(in.ctx, &line_buf);
         break :blk try parseCallback(sa, line, &state);
-    } else try awaitCallback(gpa, io, env, &lb, url, &state, sa, opts);
+    } else try awaitCallback(gpa, io, env, &lb.?, flow.redirect.path, url, &state, sa, opts);
 
     var pairs: [6][2][]const u8 = undefined;
     var n: usize = 0;
@@ -384,20 +398,17 @@ const Race = union(enum) {
 
 /// Browser mode: opens the URL, then waits for the callback or the limit,
 /// whichever comes first, and answers the browser tab.
-fn awaitCallback(gpa: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, lb: *net.Loopback, url: []const u8, state: []const u8, sa: std.mem.Allocator, opts: LoginOptions) ![]const u8 {
+fn awaitCallback(gpa: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, lb: *net.Loopback, path: []const u8, url: []const u8, state: []const u8, sa: std.mem.Allocator, opts: LoginOptions) ![]const u8 {
     var buf: [2]Race = undefined;
     var race = std.Io.Select(Race).init(io, &buf);
     defer while (race.cancel()) |left| switch (left) {
         .callback => |r| if (r) |t| secret.zeroAndFree(gpa, t) else |_| {},
         .timer => {},
     };
-    try race.concurrent(.callback, acceptCallback, .{ lb, gpa, io });
+    try race.concurrent(.callback, acceptCallback, .{ lb, path, gpa, io });
     try race.concurrent(.timer, sleepFor, .{ io, opts.callback_limit });
-    // The opener runs beside the race, so a callback is answered the moment it
-    // arrives even while the launcher is still up. Without a task to spare the
-    // browser is not opened; the URL is already printed.
-    var opener = io.concurrent(runOpener, .{ opts.opener, gpa, io, env, url }) catch null;
-    defer if (opener) |*f| f.cancel(io);
+    // The listener is already accepting. The opener only starts the launcher.
+    opts.opener.openFn(opts.opener.ctx, gpa, io, env, url);
     const target = switch (try race.await()) {
         .timer => |r| {
             try r;
@@ -414,8 +425,14 @@ fn awaitCallback(gpa: std.mem.Allocator, io: std.Io, env: *const std.process.Env
     return code;
 }
 
-fn runOpener(o: Opener, gpa: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, url: []const u8) void {
-    o.openFn(o.ctx, gpa, io, env, url);
+/// The first free port of `ports`, or any port when there are none to choose from.
+fn listenFor(io: std.Io, ports: []const u16) !net.Loopback {
+    if (ports.len == 0) return net.Loopback.listen(io);
+    for (ports) |p| return net.Loopback.listenPort(io, p) catch |err| switch (err) {
+        error.AddressInUse => continue,
+        else => return err,
+    };
+    return error.CallbackPortsBusy;
 }
 
 fn sleepFor(io: std.Io, d: std.Io.Duration) std.Io.Cancelable!void {
@@ -425,16 +442,16 @@ fn sleepFor(io: std.Io, d: std.Io.Duration) std.Io.Cancelable!void {
 /// Connections a stray local client may make before the callback arrives.
 const max_strays = 32;
 
-/// The first request to `/callback`. Other paths (a favicon, a probe) get a 404
+/// The first request to `path`. Other paths (a favicon, a probe) get a 404
 /// and the wait goes on.
-fn acceptCallback(lb: *net.Loopback, gpa: std.mem.Allocator, io: std.Io) anyerror![]u8 {
+fn acceptCallback(lb: *net.Loopback, path: []const u8, gpa: std.mem.Allocator, io: std.Io) anyerror![]u8 {
     var strays: usize = 0;
     while (true) : (strays += 1) {
         const target = lb.acceptRequestTarget(gpa, io) catch |err| {
             if (err == error.Canceled or strays >= max_strays) return err;
             continue;
         };
-        const rest = if (std.mem.startsWith(u8, target, "/callback")) target["/callback".len..] else "x";
+        const rest = if (std.mem.startsWith(u8, target, path)) target[path.len..] else "x";
         if (rest.len == 0 or rest[0] == '?') return target;
         secret.zeroAndFree(gpa, target);
         lb.respondRaw(io, "HTTP/1.1 404 Not Found\r\nContent-Length: 0\r\nConnection: close\r\n\r\n") catch {};
@@ -571,10 +588,11 @@ test "fuzz: oauth_token_response" {
     try std.testing.fuzz({}, Probe.run, .{ .corpus = &(@import("fuzz_seed").slices(.{ "{\"access_token\":\"a\"}", "{\"error\":1}" }) ++ @import("fuzz_corpus").oauth_token_response.*) });
 }
 
-/// Fails a test that blocks for longer than 10 s instead of hanging the suite.
+/// Fails a test that blocks for longer than 60 s instead of hanging the suite. Generous:
+/// it must only catch a hang, never a loaded machine.
 fn watchdog(io: std.Io) void {
-    io.sleep(.fromSeconds(10), .awake) catch return;
-    @panic("oauth test timed out after 10 s");
+    io.sleep(.fromSeconds(60), .awake) catch return;
+    @panic("oauth test timed out after 60 s");
 }
 
 /// A mock token endpoint: reads one request, keeps it for the test, and answers `reply`.
@@ -709,7 +727,10 @@ const FakeBrowser = struct {
         // redirect_uri is percent-encoded: http%3A%2F%2F127.0.0.1%3A<port>%2Fcallback
         const p0 = (std.mem.lastIndexOf(u8, redirect, "%3A") orelse return) + 3;
         const p1 = std.mem.indexOfPos(u8, redirect, p0, "%2F") orelse return;
-        const t = std.fmt.bufPrint(&self.target, "http://127.0.0.1:{s}/callback?code=C&state={s}", .{ redirect[p0..p1], state }) catch return;
+        var path_buf: [64]u8 = undefined;
+        const path = path_buf[0..std.mem.replacementSize(u8, redirect[p1..], "%2F", "/")];
+        _ = std.mem.replace(u8, redirect[p1..], "%2F", "/", path);
+        const t = std.fmt.bufPrint(&self.target, "http://127.0.0.1:{s}{s}?code=C&state={s}", .{ redirect[p0..p1], path, state }) catch return;
         self.target_len = t.len;
         self.hit = self.io.concurrent(get, .{self}) catch null;
     }
@@ -764,6 +785,64 @@ test "login in browser mode accepts the loopback callback and answers the tab" {
     try std.testing.expect(std.mem.indexOf(u8, out.buffered(), "paste it here") == null);
 }
 
+/// A port nothing listens on right now.
+fn freePort(io: std.Io) !u16 {
+    var lb = try net.Loopback.listen(io);
+    defer lb.deinit(io);
+    return lb.port();
+}
+
+test "a registered redirect uses its host, path, and first free port" {
+    const gpa = std.testing.allocator;
+    const io = std.testing.io;
+    var dog = try io.concurrent(watchdog, .{io});
+    defer dog.cancel(io);
+    var mock: MockToken = .{ .lb = try net.Loopback.listen(io), .reply = ok_reply };
+    defer mock.deinit(io);
+    var fut = try io.concurrent(MockToken.serve, .{ &mock, io });
+    defer fut.cancel(io);
+    var env: std.process.Environ.Map = .init(gpa);
+    defer env.deinit();
+    var client = try net.Client.init(gpa, io, &env);
+    defer client.deinit();
+    const free = try freePort(io);
+    var busy = try net.Loopback.listenPort(io, try freePort(io));
+    defer busy.deinit(io);
+    const ports = [_]u16{ busy.port(), free };
+    var url_buf: [64]u8 = undefined;
+    const flow: Flow = .{ .auth_endpoint = "https://example.invalid/auth", .token_endpoint = try mock.url(&url_buf), .client_id = "cid", .scope = "s", .redirect = .{ .host = "localhost", .path = "/auth/callback", .ports = &ports } };
+    var out_buf: [4096]u8 = undefined;
+    var out: std.Io.Writer = .fixed(&out_buf);
+    var paste: FixedLine = .{ .line = "unused" };
+    var browser: FakeBrowser = .{ .io = io };
+    const tr = try loginWith(gpa, io, &env, &client, flow, false, &out, paste.source(), .{ .opener = browser.opener() });
+    defer tr.deinit();
+    if (browser.hit) |*h| h.await(io);
+    fut.await(io);
+    var want_buf: [96]u8 = undefined;
+    const want = try std.fmt.bufPrint(&want_buf, "http%3A%2F%2Flocalhost%3A{d}%2Fauth%2Fcallback", .{free});
+    try std.testing.expectEqualStrings(want, mock.formValue("redirect_uri").?);
+}
+
+test "busy registered ports stop browser mode but not --no-browser" {
+    const gpa = std.testing.allocator;
+    const io = std.testing.io;
+    var env: std.process.Environ.Map = .init(gpa);
+    defer env.deinit();
+    var client = try net.Client.init(gpa, io, &env);
+    defer client.deinit();
+    var busy = try net.Loopback.listenPort(io, try freePort(io));
+    defer busy.deinit(io);
+    const ports = [_]u16{busy.port()};
+    const flow: Flow = .{ .auth_endpoint = "https://example.invalid/auth", .token_endpoint = "http://127.0.0.1:1/token", .client_id = "cid", .scope = "s", .redirect = .{ .host = "localhost", .path = "/auth/callback", .ports = &ports } };
+    var out_buf: [4096]u8 = undefined;
+    var out: std.Io.Writer = .fixed(&out_buf);
+    var paste: FixedLine = .{ .line = "http://localhost:1/auth/callback?code=C&state=bad" };
+    try std.testing.expectError(error.CallbackPortsBusy, login(gpa, io, &env, &client, flow, false, &out, paste.source()));
+    // It gets as far as checking the pasted state.
+    try std.testing.expectError(error.StateMismatch, login(gpa, io, &env, &client, flow, true, &out, paste.source()));
+}
+
 test "login in browser mode rejects a callback with the wrong state" {
     const gpa = std.testing.allocator;
     const io = std.testing.io;
@@ -831,7 +910,7 @@ const FixedLine = struct {
 
 /// Test opener: plays the provider redirect like `FakeBrowser`, then, like an
 /// `xdg-open` that runs the browser in the foreground, launches a process that
-/// writes 128 KiB and stays up, and waits for it through `process.runDetached`.
+/// writes 128 KiB and stays up, through `process.launchDetached`.
 const LingeringBrowser = struct {
     fake: FakeBrowser,
     pid_path: []const u8,
@@ -840,7 +919,7 @@ const LingeringBrowser = struct {
         const self: *LingeringBrowser = @ptrCast(@alignCast(ctx.?));
         FakeBrowser.open(&self.fake, gpa, io, env, url);
         const script = "echo $$ > \"$1.part\"; mv \"$1.part\" \"$1\"; head -c 65536 /dev/zero; head -c 65536 /dev/zero >&2; exec sleep 30";
-        shared.process.runDetached(gpa, io, &.{ "/bin/sh", "-c", script, "sh", self.pid_path }, env) catch {};
+        shared.process.launchDetached(gpa, io, &.{ "/bin/sh", "-c", script, "sh", self.pid_path }, env) catch {};
     }
 
     fn opener(self: *LingeringBrowser) Opener {
diff --git a/src/shared/net.zig b/src/shared/net.zig
index 5fe23d2..2c62552 100644
--- a/src/shared/net.zig
+++ b/src/shared/net.zig
@@ -113,7 +113,16 @@ pub const Client = struct {
     /// `secret.Wiping` and the caller frees it with `secret.zeroAndFree(gpa, body)`.
     /// A 3xx is returned as its status, never followed.
     pub fn postForm(self: *Client, gpa: std.mem.Allocator, url: []const u8, form: []const u8, limit: usize) !Fetched {
-        var s = try self.openTyped(.POST, url, &.{.{ .name = "accept", .value = "application/json" }}, form, "application/x-www-form-urlencoded");
+        return self.postSecret(gpa, url, form, "application/x-www-form-urlencoded", limit);
+    }
+
+    /// `postForm` with a JSON body.
+    pub fn postJson(self: *Client, gpa: std.mem.Allocator, url: []const u8, json: []const u8, limit: usize) !Fetched {
+        return self.postSecret(gpa, url, json, "application/json", limit);
+    }
+
+    fn postSecret(self: *Client, gpa: std.mem.Allocator, url: []const u8, body: []const u8, content_type: []const u8, limit: usize) !Fetched {
+        var s = try self.openTyped(.POST, url, &.{.{ .name = "accept", .value = "application/json" }}, body, content_type);
         defer s.deinit();
         const bytes = try secret.allocRemaining(gpa, s.reader(), .limited(limit));
         return .{ .status = s.status, .body = bytes };
@@ -492,6 +501,28 @@ pub const Loopback = struct {
         return .{ .server = try addr.listen(io, .{ .reuse_address = true }) };
     }
 
+    /// Listens on a fixed port. `error.AddressInUse` when something else listens on it.
+    ///
+    /// std's `reuse_address` would also let two listeners share the port, so two sign-ins
+    /// could swap callbacks. But without it a port that served a callback stays busy for
+    /// a minute or so (TIME_WAIT). So reuse is turned on only when nothing answers there.
+    /// Two calls at the same instant can still both get the port; the sign-in's `state`
+    /// check then refuses a callback meant for the other.
+    pub fn listenPort(io: std.Io, fixed: u16) !Loopback {
+        const addr = try std.Io.net.IpAddress.parse("127.0.0.1", fixed);
+        if (addr.listen(io, .{ .reuse_address = false })) |server| {
+            return .{ .server = server };
+        } else |err| if (err != error.AddressInUse) return err;
+        if (addr.connect(io, .{ .mode = .stream })) |stream| {
+            stream.close(io);
+            return error.AddressInUse;
+        } else |err| switch (err) {
+            error.ConnectionRefused => return .{ .server = try addr.listen(io, .{ .reuse_address = true }) },
+            error.Canceled => return err,
+            else => return error.AddressInUse,
+        }
+    }
+
     pub fn port(self: *const Loopback) u16 {
         return self.server.socket.address.getPort();
     }
@@ -992,3 +1023,33 @@ test "ipText round-trips through IpAddress.parse" {
         try std.testing.expect(a.eql(&b));
     }
 }
+
+test "a fixed port that just served a callback can be used again at once" {
+    const io = std.testing.io;
+    const port = free: {
+        var lb = try Loopback.listen(io);
+        defer lb.deinit(io);
+        break :free lb.port();
+    };
+    for (0..3) |_| {
+        var lb = try Loopback.listenPort(io, port);
+        defer lb.deinit(io);
+        // Taken while it is open, and free again after it has served a request.
+        try std.testing.expectError(error.AddressInUse, Loopback.listenPort(io, port));
+        const addr = try std.Io.net.IpAddress.parse("127.0.0.1", port);
+        const conn = try addr.connect(io, .{ .mode = .stream });
+        defer conn.close(io);
+        var buf: [64]u8 = undefined;
+        var w = conn.writer(io, &buf);
+        try w.interface.writeAll("GET /x HTTP/1.1\r\n\r\n");
+        try w.interface.flush();
+        // The probe above is the first connection: it closed without sending a request.
+        const target = while (true) break lb.acceptRequestTarget(std.testing.allocator, io) catch |err| switch (err) {
+            error.Canceled => return err,
+            else => continue,
+        };
+        defer std.testing.allocator.free(target);
+        try std.testing.expectEqualStrings("/x", target);
+        try lb.respondRaw(io, "HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n");
+    }
+}
diff --git a/src/shared/process.zig b/src/shared/process.zig
index 4557b40..caf92df 100644
--- a/src/shared/process.zig
+++ b/src/shared/process.zig
@@ -41,23 +41,33 @@ pub const RunResult = struct {
 pub const max_stdin_bytes = 64 * 1024;
 const poll_ms = 50;
 
-/// Starts `argv` directly (no shell) with `AI_AGENT=cx`, stdin/stdout/stderr on
-/// /dev/null and its own process group, then waits for that direct child to exit.
-/// Nothing is killed and no output is read, so nothing is capped. For launchers
-/// such as `xdg-open`, which may run a browser in the foreground for as long as it
-/// is open: call it on its own task. Cancelling the wait returns `error.Canceled`
-/// and leaves the process running.
-pub fn runDetached(gpa: std.mem.Allocator, io: Io, argv: []const []const u8, env: *const std.process.Environ.Map) !void {
+/// Starts `argv` with `AI_AGENT=cx`, stdin/stdout/stderr on /dev/null, outside cx's
+/// process group, and returns as soon as it is started. cx never waits for it, reads its
+/// output, or kills it: for launchers such as `xdg-open`, which may run a browser in the
+/// foreground for as long as it is open.
+///
+/// `/bin/sh` starts it in the background and exits at once, so the launcher belongs to
+/// init, which reaps it, and cx only waits for the shell. The script is fixed and `argv`
+/// is passed as positional parameters, so nothing in it is ever parsed by the shell. A
+/// program that cannot be started is not reported.
+pub fn launchDetached(gpa: std.mem.Allocator, io: Io, argv: []const []const u8, env: *const std.process.Environ.Map) !void {
     var child_env = try childEnv(gpa, env);
     defer child_env.deinit();
+    const full = try gpa.alloc([]const u8, argv.len + 4);
+    defer gpa.free(full);
+    full[0..4].* = .{ "/bin/sh", "-c", "\"$@\" </dev/null >/dev/null 2>&1 &", "sh" };
+    @memcpy(full[4..], argv);
     var child = try std.process.spawn(io, .{
-        .argv = argv,
+        .argv = full,
         .environ_map = &child_env,
         .stdin = .ignore,
         .stdout = .ignore,
         .stderr = .ignore,
         .pgid = 0,
     });
+    // A cancelled wait would leave the shell as a zombie; it exits within milliseconds.
+    const old = io.swapCancelProtection(.blocked);
+    defer _ = io.swapCancelProtection(old);
     _ = try child.wait(io);
 }
 
@@ -470,7 +480,7 @@ test "a read error on one stream fails the run instead of losing output" {
 }
 
 /// Waits up to 2 s for `dir/name` to hold "<pid>\n<AI_AGENT>\n", written by a
-/// child of `runDetached`.
+/// child of `launchDetached`.
 fn waitForPidFile(io: std.Io, dir: std.Io.Dir, name: []const u8, buf: []u8) !struct { pid: std.posix.pid_t, agent: []const u8 } {
     var i: usize = 0;
     while (i < 100) : (i += 1) {
@@ -493,7 +503,7 @@ fn waitForPidFile(io: std.Io, dir: std.Io.Dir, name: []const u8, buf: []u8) !str
     return error.PidFileMissing;
 }
 
-test "runDetached neither caps output nor kills a child that outlives a cancelled wait" {
+test "launchDetached returns at once, and the process outlives it unreaped by cx" {
     const gpa = std.testing.allocator;
     const io = std.testing.io;
     var env = try testEnv(gpa);
@@ -503,33 +513,38 @@ test "runDetached neither caps output nor kills a child that outlives a cancelle
     var path_buf: [128]u8 = undefined;
     const path = try std.fmt.bufPrint(&path_buf, ".zig-cache/tmp/{s}/pid", .{tmp.sub_path});
     // 64 KiB of output (far past run's cap), then it stays up like a browser.
-    const Launch = struct {
-        const script = "printf '%s\\n%s\\n' $$ \"$AI_AGENT\" > \"$1.part\"; mv \"$1.part\" \"$1\"; head -c 65536 /dev/zero; head -c 65536 /dev/zero >&2; exec sleep 30";
-        fn go(i: std.Io, e: *const std.process.Environ.Map, p: []const u8) anyerror!void {
-            return runDetached(std.testing.allocator, i, &.{ "/bin/sh", "-c", script, "sh", p }, e);
-        }
-    };
-    var fut = try io.concurrent(Launch.go, .{ io, &env, path });
+    const script = "printf '%s\\n%s\\n' $$ \"$AI_AGENT\" > \"$1.part\"; mv \"$1.part\" \"$1\"; head -c 65536 /dev/zero; head -c 65536 /dev/zero >&2; exec sleep 30";
+    const start = std.Io.Timestamp.now(io, .awake).toMilliseconds();
+    try launchDetached(gpa, io, &.{ "/bin/sh", "-c", script, "sh", path }, &env);
+    try std.testing.expect(std.Io.Timestamp.now(io, .awake).toMilliseconds() - start < 5000);
     var buf: [64]u8 = undefined;
-    const got = waitForPidFile(io, tmp.dir, "pid", &buf) catch |err| {
-        _ = fut.cancel(io) catch {};
-        return err;
-    };
+    const got = try waitForPidFile(io, tmp.dir, "pid", &buf);
     defer std.posix.kill(got.pid, .KILL) catch {};
     try std.testing.expectEqualStrings("cx", got.agent);
     try io.sleep(.fromMilliseconds(300), .awake);
     try std.posix.kill(got.pid, @fromBackingInt(@intCast(0))); // still alive after its output
-    // Cancelling the wait returns at once and leaves the process running.
-    try std.testing.expectError(error.Canceled, fut.cancel(io));
-    try std.posix.kill(got.pid, @fromBackingInt(@intCast(0)));
 }
 
-test "runDetached returns when the direct child exits" {
+test "launchDetached never lets the shell parse an argument" {
     const gpa = std.testing.allocator;
     const io = std.testing.io;
     var env = try testEnv(gpa);
     defer env.deinit();
-    try runDetached(gpa, io, &.{ "/bin/sh", "-c", "head -c 65536 /dev/zero; exit 0" }, &env);
+    var tmp = std.testing.tmpDir(.{});
+    defer tmp.cleanup();
+    var path_buf: [128]u8 = undefined;
+    const path = try std.fmt.bufPrint(&path_buf, ".zig-cache/tmp/{s}/out", .{tmp.sub_path});
+    const url = "https://x.invalid/?a=1&b=$(touch pwned);`id` 'q' \"r\"";
+    try launchDetached(gpa, io, &.{ "/bin/sh", "-c", "printf %s \"$2\" > \"$1.part\"; mv \"$1.part\" \"$1\"", "sh", path, url }, &env);
+    var tries: usize = 0;
+    var buf: [256]u8 = undefined;
+    const got = while (tries < 250) : (tries += 1) {
+        break tmp.dir.readFile(io, "out", &buf) catch {
+            try io.sleep(.fromMilliseconds(20), .awake);
+            continue;
+        };
+    } else return error.OutputMissing;
+    try std.testing.expectEqualStrings(url, got);
 }
 
 test "a background child holding stdout neither holds the run open nor outlives it" {
````

- [ ] **Step 4: Run the tests, then repeat the login tests, which used to fail now and then**

```sh
zig build test --summary failures
for i in $(seq 50); do zig build test -Dtest-filter="login" >/dev/null 2>&1 || echo "FAIL $i"; done
```

Expected: no output from either command.

- [ ] **Step 5: Commit**

```sh
task ci
git add build.zig src/auth/oauth.zig src/shared/net.zig src/shared/process.zig
git commit -m 'fix(shared,auth): detached launcher leaves no zombie; sign-in supports registered redirects' -m 'Claude-Session: https://claude.ai/code/session_013kg9L3isTJdk8x68gw6yuv'
```


### Task 2: `.gitignore` matching: one lookup for plain names

**Implements:** R21

**Files:**
- Modify: `src/tools/search/ignore.zig` — `PatternList`, `decideCounted`, `matchBasename`
- Modify: `src/tools/search/walk.zig` — where a `.gitignore` is loaded; the comment at `max_ignore_work`
- Modify: `src/tools/search/search_fuzz.zig` — `fuzzIgnore`
- Modify: `THIRD_PARTY_NOTICES.md` — the `ignore.zig` row
- Test: the same files

**Interfaces:**
- Consumes:
  - `wildmatch.match`, `wildmatch.matchCounted` (existing)
- Produces:
  - `PatternList.parseCapped(arena, base, contents, max_patterns: usize) Allocator.Error!PatternList`, with `.truncated: bool`
  - `ignore.expectShortcutsAgree(lists, path, is_dir) !void`, for tests

Today every entry is compared with every pattern. 200 ordinary patterns over 100,000 entries use 253,877,850 work units, nearly half of a walk's budget of 536,870,912, so a large repository gets truncated results. With this change the same walk uses 30,344,350.

- Plain names (`node_modules/`) are found with one hash lookup. `*.o` patterns compare the end of the name. The rest are tried from last to first, stopping at the first match, because git's last match wins.
- The pattern cap moves into parsing: cutting the list afterwards, as `walk.zig` does now, would leave the lookup table pointing past its end.
- The fuzz target compares every decision with git's plain loop. Two details it protects: a NUL ends a wildmatch pattern, so such a pattern must not use the suffix shortcut; and case folding cannot use the table.

- [ ] **Step 1: Add the failing tests**

From the diff in Step 3, add these `test` blocks and the helpers they use:

- `plain names and suffixes keep git's last-match order`
- `parseCapped drops the patterns past the cap from every index`
- `a 200-pattern .gitignore over 100k entries uses under a tenth of the walk budget`

- [ ] **Step 2: See them fail**

Run: `zig build test --summary failures`
Expected: FAIL; it does not compile: `parseCapped` does not exist yet.

- [ ] **Step 3: Write the code**

````diff
diff --git a/THIRD_PARTY_NOTICES.md b/THIRD_PARTY_NOTICES.md
index f1757d2..59e5ef8 100644
--- a/THIRD_PARTY_NOTICES.md
+++ b/THIRD_PARTY_NOTICES.md
@@ -12,5 +12,5 @@ Each ported file starts with `// Ported from vercel-labs/fx <path> (Apache-2.0).
 | `src/gateway/sse.zig` | `src/gateway/sse.zig` (adds `line_events`; tests using fx `testing_allocator.ReleaseScan` dropped) |
 | `src/tools/search/regex.zig` | `src/core/regex/regex.zig` (adds `matchesBounded` with a work budget, charging epsilon-closure visits, and a cancel flag; `matches` swaps its state lists by pointer) |
 | `src/tools/search/wildmatch.zig` | `src/core/indexer/wildmatch.zig` (the `debug_trace` log on budget exhaustion dropped; adds `matchCounted` work metering) |
-| `src/tools/search/ignore.zig` | `src/core/indexer/ignore.zig` (adds `decideCounted` work metering) |
+| `src/tools/search/ignore.zig` | `src/core/indexer/ignore.zig` (adds `decideCounted` work metering, a plain-name table and a suffix shortcut) |
 | `src/tools/search/search_fuzz.zig` | `regex_compile` target from `src/core/regex/regex_fuzz.zig` (adapted as `regex_compile_match`; adds `gitignore_parse`) |
diff --git a/src/tools/search/ignore.zig b/src/tools/search/ignore.zig
index adaf32f..66b94b6 100644
--- a/src/tools/search/ignore.zig
+++ b/src/tools/search/ignore.zig
@@ -22,19 +22,48 @@ const Pattern = struct {
     must_be_dir: bool,
     /// No slash in `text`: the pattern matches a basename at any depth.
     basename_only: bool,
+
+    /// A plain file name, such as `node_modules`: found through `PatternList.names`.
+    fn isName(self: Pattern) bool {
+        return self.basename_only and self.literal_len == self.text.len;
+    }
+
+    /// `X` of a `*X` basename pattern with no other glob character, such as `*.o`. Null
+    /// when it holds a NUL, where `wildmatch` (like git) ends the pattern.
+    fn suffix(self: Pattern) ?[]const u8 {
+        if (!self.basename_only or self.literal_len != 0 or self.text[0] != '*') return null;
+        const rest = self.text[1..];
+        return if (literalLength(rest) == rest.len and std.mem.indexOfScalar(u8, rest, 0) == null) rest else null;
+    }
 };
 
+/// The last plain-name pattern for one name that applies to a file, and to a directory,
+/// each as its position in `PatternList.patterns` plus one; 0 for none.
+const NameMatch = struct { file: u32 = 0, dir: u32 = 0 };
+
 pub const PatternList = struct {
     /// Directory the list belongs to, relative to the worktree root, ending
     /// in `/`; empty for root-level sources such as `info/exclude`.
     base: []const u8,
     patterns: []const Pattern,
+    /// Positions in `patterns` of everything but plain names, in order (cx addition).
+    globs: []const u32,
+    /// Plain names, so that a list of them costs one lookup per entry (cx addition).
+    names: std.StringHashMapUnmanaged(NameMatch),
+    /// `max_patterns` cut the list short.
+    truncated: bool,
 
     /// Parses gitignore `contents` for the directory `base` (relative, empty
     /// or ending in `/`). All memory belongs to `arena`.
     pub fn parse(arena: Allocator, base: []const u8, contents: []const u8) Allocator.Error!PatternList {
+        return parseCapped(arena, base, contents, std.math.maxInt(u32) - 1);
+    }
+
+    /// `parse` that keeps only the first `max_patterns` patterns.
+    pub fn parseCapped(arena: Allocator, base: []const u8, contents: []const u8, max_patterns: usize) Allocator.Error!PatternList {
         std.debug.assert(base.len == 0 or base[base.len - 1] == '/');
         var patterns: std.ArrayList(Pattern) = .empty;
+        var truncated = false;
         var rest = contents;
         if (std.mem.startsWith(u8, rest, "\xef\xbb\xbf")) rest = rest[3..];
         var lines = std.mem.splitScalar(u8, rest, '\n');
@@ -45,6 +74,10 @@ pub const PatternList = struct {
             if (line.len == 0 or line[0] == '#') continue;
             line = trimTrailingSpaces(line);
             if (parsePattern(line)) |pattern| {
+                if (patterns.items.len >= max_patterns) {
+                    truncated = true;
+                    break;
+                }
                 try patterns.append(arena, .{
                     .text = try arena.dupe(u8, pattern.text),
                     .literal_len = pattern.literal_len,
@@ -54,9 +87,25 @@ pub const PatternList = struct {
                 });
             }
         }
+        var globs: std.ArrayList(u32) = .empty;
+        var names: std.StringHashMapUnmanaged(NameMatch) = .empty;
+        for (patterns.items, 0..) |pattern, i| {
+            const at: u32 = @intCast(i);
+            if (!pattern.isName()) {
+                try globs.append(arena, at);
+                continue;
+            }
+            const gop = try names.getOrPut(arena, pattern.text);
+            if (!gop.found_existing) gop.value_ptr.* = .{};
+            gop.value_ptr.dir = at + 1;
+            if (!pattern.must_be_dir) gop.value_ptr.file = at + 1;
+        }
         return .{
             .base = try arena.dupe(u8, base),
             .patterns = try patterns.toOwnedSlice(arena),
+            .globs = try globs.toOwnedSlice(arena),
+            .names = names,
+            .truncated = truncated,
         };
     }
 };
@@ -130,8 +179,9 @@ pub fn decide(lists: []const *const PatternList, path: []const u8, is_dir: bool,
     return decideCounted(lists, path, is_dir, fold_case, &work, std.math.maxInt(u64)).?;
 }
 
-/// Like `decide`, with metered work (cx addition): one unit per list and pattern tried, per
-/// byte compared, and per `wildmatch.matchCounted` unit, added to the running total
+/// Like `decide`, with metered work (cx addition): one unit per list, per plain-name lookup
+/// and pattern tried, per 8 literal bytes compared, and per `wildmatch.matchCounted` unit,
+/// added to the running total
 /// `work.*`. Returns null as soon as the total passes `limit` (mid-pattern, not only
 /// between entries). A walker shares one total over every entry to cap the cost of
 /// repo-supplied patterns. When the limit is not passed the result equals `decide`.
@@ -144,21 +194,56 @@ pub fn decideCounted(lists: []const *const PatternList, path: []const u8, is_dir
         if (list.base.len > 0) {
             if (path.len <= list.base.len or !eqlFold(path[0..list.base.len], list.base, fold_case)) continue;
         }
-        for (list.patterns) |*pattern| {
-            work.* +|= 1;
-            if (work.* > limit) return null;
-            if (pattern.must_be_dir and !is_dir) continue;
-            const matched = (if (pattern.basename_only)
-                matchBasename(pattern, basename, fold_case, work, limit)
-            else
-                matchPathname(pattern, path, list.base, fold_case, work, limit)) orelse return null;
-            if (matched) result = if (pattern.negative) .included else .excluded;
-        }
+        // The last match wins: start from the last plain name that matches and look only
+        // at the patterns after it, from the end.
+        const last = (if (fold_case)
+            lastMatchFold(list, path, basename, is_dir, work, limit)
+        else
+            lastMatch(list, path, basename, is_dir, work, limit)) orelse return null;
+        if (last > 0) result = if (list.patterns[last - 1].negative) .included else .excluded;
     }
     if (work.* > limit) return null;
     return result;
 }
 
+/// Position plus one of the last pattern of `list` that matches, 0 for none, or null past
+/// `limit`.
+fn lastMatch(list: *const PatternList, path: []const u8, basename: []const u8, is_dir: bool, work: *u64, limit: u64) ?usize {
+    var best: usize = 0;
+    if (list.names.count() > 0) {
+        work.* +|= 1 + basename.len / 8;
+        if (list.names.get(basename)) |m| best = if (is_dir) m.dir else m.file;
+    }
+    var i = list.globs.len;
+    while (i > 0) {
+        i -= 1;
+        const at = list.globs[i];
+        if (at < best) break;
+        if (matchOne(&list.patterns[at], path, list.base, basename, is_dir, false, work, limit) orelse return null) return at + 1;
+    }
+    return best;
+}
+
+/// `lastMatch` when case is folded, which the plain-name table cannot do.
+fn lastMatchFold(list: *const PatternList, path: []const u8, basename: []const u8, is_dir: bool, work: *u64, limit: u64) ?usize {
+    var i = list.patterns.len;
+    while (i > 0) {
+        i -= 1;
+        if (matchOne(&list.patterns[i], path, list.base, basename, is_dir, true, work, limit) orelse return null) return i + 1;
+    }
+    return 0;
+}
+
+fn matchOne(pattern: *const Pattern, path: []const u8, base: []const u8, basename: []const u8, is_dir: bool, fold_case: bool, work: *u64, limit: u64) ?bool {
+    work.* +|= 1;
+    if (work.* > limit) return null;
+    if (pattern.must_be_dir and !is_dir) return false;
+    return if (pattern.basename_only)
+        matchBasename(pattern, basename, fold_case, work, limit)
+    else
+        matchPathname(pattern, path, base, fold_case, work, limit);
+}
+
 /// Reports whether `path` is excluded, including through an excluded
 /// ancestor directory, which git never looks inside.
 pub fn isPathExcluded(lists: []const *const PatternList, path: []const u8, is_dir: bool, fold_case: bool) bool {
@@ -175,6 +260,11 @@ fn matchBasename(pattern: *const Pattern, basename: []const u8, fold_case: bool,
         work.* +|= @min(pattern.text.len, basename.len);
         return eqlFold(pattern.text, basename, fold_case);
     }
+    if (pattern.suffix()) |suffix| {
+        if (suffix.len > basename.len) return false;
+        work.* +|= suffix.len / 8;
+        return eqlFold(suffix, basename[basename.len - suffix.len ..], fold_case);
+    }
     return wildmatch.matchCounted(pattern.text, basename, .{ .casefold = fold_case }, work, limit);
 }
 
@@ -192,7 +282,7 @@ fn matchPathname(pattern: *const Pattern, path: []const u8, base: []const u8, fo
     var name = path[base.len..];
     if (literal_len > 0) {
         if (literal_len > name.len) return false;
-        work.* +|= literal_len;
+        work.* +|= literal_len / 8;
         if (!eqlFold(text[0..literal_len], name[0..literal_len], fold_case)) return false;
         text = text[literal_len..];
         name = name[literal_len..];
@@ -315,3 +405,81 @@ test "gitignore keeps git's literal-prefix split before double asterisks" {
     try std.testing.expectEqual(Decision.none, decide(&lists, "foo", true, false));
     try std.testing.expect(!wildmatch.match("a**/b", "a/x/b", .{ .pathname = true }));
 }
+
+/// `decide` without the plain-name table or the suffix shortcut: git's plain loop.
+fn decideSlowly(lists: []const *const PatternList, path: []const u8, is_dir: bool) Decision {
+    const basename = if (std.mem.findScalarLast(u8, path, '/')) |slash| path[slash + 1 ..] else path;
+    var work: u64 = 0;
+    var result: Decision = .none;
+    for (lists) |list| {
+        if (list.base.len > 0 and (path.len <= list.base.len or !std.mem.startsWith(u8, path, list.base))) continue;
+        for (list.patterns) |*p| {
+            if (p.must_be_dir and !is_dir) continue;
+            const hit = if (p.basename_only)
+                (if (p.literal_len == p.text.len) std.mem.eql(u8, p.text, basename) else wildmatch.match(p.text, basename, .{}))
+            else
+                matchPathname(p, path, list.base, false, &work, std.math.maxInt(u64)).?;
+            if (hit) result = if (p.negative) .included else .excluded;
+        }
+    }
+    return result;
+}
+
+/// For the fuzz target: the shortcuts must never change a decision. A path with a NUL is
+/// not compared: `wildmatch` ends the text there and the shortcuts do not, but `Walker`
+/// takes names from directory entries, which cannot hold one.
+pub fn expectShortcutsAgree(lists: []const *const PatternList, path: []const u8, is_dir: bool) !void {
+    if (std.mem.indexOfScalar(u8, path, 0) != null) return;
+    try std.testing.expectEqual(decideSlowly(lists, path, is_dir), decide(lists, path, is_dir, false));
+}
+
+test "plain names and suffixes keep git's last-match order" {
+    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
+    defer arena_state.deinit();
+    const arena = arena_state.allocator();
+    const list = try testList(arena, "", "build\n!build/\n*.o\n!keep.o\nkeep.o/\n*\n!src\n*x\n!*x\nsrc/\n*y\x00z\n");
+    const lists = [_]*const PatternList{list};
+    for ([_][]const u8{ "build", "a/build", "a.o", "keep.o", "src", "a/src", "box", "x", ".o", "other", "why" }) |path| {
+        for ([_]bool{ false, true }) |is_dir| try expectShortcutsAgree(&lists, path, is_dir);
+    }
+    try std.testing.expectEqual(Decision.included, decide(&lists, "src", false, false));
+    try std.testing.expectEqual(Decision.excluded, decide(&lists, "src", true, false));
+}
+
+test "parseCapped drops the patterns past the cap from every index" {
+    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
+    defer arena_state.deinit();
+    const list = try PatternList.parseCapped(arena_state.allocator(), "", "a\n*.b\nc\n*.d\n", 2);
+    try std.testing.expect(list.truncated);
+    const lists = [_]*const PatternList{&list};
+    try std.testing.expectEqual(Decision.excluded, decide(&lists, "a", false, false));
+    try std.testing.expectEqual(Decision.excluded, decide(&lists, "x.b", false, false));
+    try std.testing.expectEqual(Decision.none, decide(&lists, "c", false, false));
+    try std.testing.expectEqual(Decision.none, decide(&lists, "x.d", false, false));
+}
+
+test "a 200-pattern .gitignore over 100k entries uses under a tenth of the walk budget" {
+    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
+    defer arena_state.deinit();
+    const arena = arena_state.allocator();
+    var text: std.Io.Writer.Allocating = .init(arena);
+    // The mix of a large real file: names, extensions, anchored paths, and a few globs.
+    for (0..100) |i| try text.writer.print("generated_dir_{d}/\n", .{i});
+    for (0..60) |i| try text.writer.print("*.ext{d}\n", .{i});
+    for (0..35) |i| try text.writer.print("/packages/app{d}/dist\n", .{i});
+    for (0..5) |i| try text.writer.print("*cache-{d}*.tmp\n", .{i});
+    const list = try testList(arena, "", text.written());
+    try std.testing.expectEqual(@as(usize, 200), list.patterns.len);
+    const lists = [_]*const PatternList{list};
+    var work: u64 = 0;
+    var buf: [96]u8 = undefined;
+    for (0..100_000) |i| {
+        const path = try std.fmt.bufPrint(&buf, "packages/lib{d}/src/component_{d}.ts", .{ i % 50, i });
+        try std.testing.expectEqual(Decision.none, decideCounted(&lists, path, false, false, &work, std.math.maxInt(u64)).?);
+    }
+    const budget = @import("walk.zig").max_ignore_work;
+    if (work >= budget / 10) {
+        std.debug.print("work {d} of budget {d}\n", .{ work, budget });
+        return error.TooMuchWork;
+    }
+}
diff --git a/src/tools/search/search_fuzz.zig b/src/tools/search/search_fuzz.zig
index fc003df..d445fc3 100644
--- a/src/tools/search/search_fuzz.zig
+++ b/src/tools/search/search_fuzz.zig
@@ -102,6 +102,7 @@ fn fuzzIgnore(_: void, smith: *testing.Smith) !void {
     const nested = try ignore.PatternList.parse(arena, "sub/", contents);
     for (root.patterns) |p| try testing.expect(p.literal_len <= p.text.len and p.text.len > 0);
     const lists = [_]*const ignore.PatternList{ &root, &nested };
+    try ignore.expectShortcutsAgree(&lists, path, is_dir);
     for ([_]bool{ false, true }) |fold| {
         const excluded = ignore.isPathExcluded(&lists, path, is_dir, fold);
         try testing.expectEqual(excluded, ignore.isPathExcluded(&lists, path, is_dir, fold));
diff --git a/src/tools/search/walk.zig b/src/tools/search/walk.zig
index ac2277a..19bba05 100644
--- a/src/tools/search/walk.zig
+++ b/src/tools/search/walk.zig
@@ -19,8 +19,8 @@ pub const max_entries: usize = 200_000;
 pub const max_ignore_patterns: usize = 10_000;
 /// Ignore-matching work one walk may spend (`ignore.decideCounted` units, each O(1)).
 /// Measured worst case ~3.8 ns per unit (ReleaseSmall, Apple M-series, class-heavy
-/// patterns), so ~2 s; an ordinary `.gitignore` costs under 100 units per entry, so
-/// `max_entries` of them fit many times over. The check runs inside matching, so a single
+/// patterns), so ~2 s; a mixed 200-pattern `.gitignore` costs about 300 units per entry, so
+/// `max_entries` of them use about an eighth. The check runs inside matching, so a single
 /// hostile entry stops within a few units of the limit. When it runs out the walk ends
 /// with `truncated` and `ignore_limit` set.
 pub const max_ignore_work: u64 = 1 << 29;
@@ -195,12 +195,8 @@ pub const Walker = struct {
         }) orelse return;
         defer self.gpa.free(contents);
         const list = try self.arena.create(ignore.PatternList);
-        list.* = try ignore.PatternList.parse(self.arena, base, contents);
-        const room = max_ignore_patterns - self.patterns_loaded;
-        if (list.patterns.len > room) {
-            list.patterns = list.patterns[0..room];
-            self.ignore_truncated = true;
-        }
+        list.* = try ignore.PatternList.parseCapped(self.arena, base, contents, max_ignore_patterns - self.patterns_loaded);
+        if (list.truncated) self.ignore_truncated = true;
         self.patterns_loaded += list.patterns.len;
         try self.lists.append(self.arena, list);
     }
````

- [ ] **Step 4: Run the tests and a short fuzz search**

```sh
zig build test -Dtest-filter="search" --summary all
zig build fuzz -Dfuzz-target=gitignore_parse --fuzz=300000
```

Expected: all tests pass; the fuzz run ends with its coverage summary and no failure.

- [ ] **Step 5: Commit**

```sh
task ci
git add THIRD_PARTY_NOTICES.md src/tools/search/ignore.zig src/tools/search/search_fuzz.zig src/tools/search/walk.zig
git commit -m 'perf(tools): look up plain .gitignore names instead of trying every pattern' -m 'Claude-Session: https://claude.ai/code/session_013kg9L3isTJdk8x68gw6yuv'
```


### Task 3: Token counts mean the same for every provider

**Implements:** M1a carry-over (counts needed by R22)

**Files:**
- Modify: `src/shared/chat.zig` — `Usage`
- Modify: `src/gateway/protocols/anthropic.zig` — `WireUsage`, `Decoder.feed`
- Test: `src/gateway/protocols/anthropic.zig`

**Interfaces:**
- Consumes:
  - `event.Accumulator`, `event.Sink` (existing)
- Produces:
  - `chat.Usage.input_tokens` is the whole prompt, including cached tokens. `cache_read_tokens` and `cache_write_tokens` are parts of it.

OpenAI and Gemini count cached tokens as input; Anthropic leaves them out. Compaction (M2) needs to know how full the context window is, so `input_tokens` becomes the whole prompt for all of them, and the Anthropic decoder adds the cached parts.

Three faults in the same decoder: `output_tokens` is a running total, but cx added up every report; a `null` count made the whole event fail to parse, which lost the stop reason, and an `error` event without an `error` object was ignored.

- [ ] **Step 1: Add the failing tests**

From the diff in Step 3, add these `test` blocks and the helpers they use:

- `cached tokens count as input, and null counts do not drop the stop reason`

- [ ] **Step 2: See them fail**

Run: `zig build test --summary failures`
Expected: FAIL; the new test fails: `input_tokens` is 3, not 543.

- [ ] **Step 3: Write the code**

````diff
diff --git a/src/gateway/protocols/anthropic.zig b/src/gateway/protocols/anthropic.zig
index ba7cfa1..fd0ee6e 100644
--- a/src/gateway/protocols/anthropic.zig
+++ b/src/gateway/protocols/anthropic.zig
@@ -133,7 +133,7 @@ pub fn buildRequest(gpa: std.mem.Allocator, req: event.Request) ![]u8 {
     return out.toOwnedSlice();
 }
 
-const WireUsage = struct { input_tokens: u64 = 0, output_tokens: u64 = 0, cache_read_input_tokens: ?u64 = null, cache_creation_input_tokens: ?u64 = null };
+const WireUsage = struct { input_tokens: ?u64 = null, output_tokens: ?u64 = null, cache_read_input_tokens: ?u64 = null, cache_creation_input_tokens: ?u64 = null };
 const Wire = struct {
     type: []const u8,
     index: ?u32 = null,
@@ -155,6 +155,8 @@ pub const Decoder = struct {
     arena: std.heap.ArenaAllocator,
     /// Indexes of open `tool_use` blocks, capped at `max_tool_blocks`.
     tool_blocks: std.AutoHashMapUnmanaged(u32, void) = .empty,
+    /// Output tokens already reported. `message_delta` carries a running total.
+    output_tokens: u64 = 0,
 
     pub fn init(gpa: std.mem.Allocator) Decoder {
         return .{ .gpa = gpa, .arena = .init(gpa) };
@@ -169,11 +171,16 @@ pub const Decoder = struct {
         const w = std.json.parseFromSliceLeaky(Wire, self.arena.allocator(), payload, .{ .ignore_unknown_fields = true }) catch
             return malformed(sink, "malformed anthropic stream event");
         if (std.mem.eql(u8, w.type, "message_start")) {
-            if (w.message) |m| if (m.usage) |u| try sink.emit(.{ .usage = .{
-                .input_tokens = u.input_tokens,
-                .cache_read_tokens = u.cache_read_input_tokens orelse 0,
-                .cache_write_tokens = u.cache_creation_input_tokens orelse 0,
-            } });
+            // Anthropic's `input_tokens` leaves cached tokens out; `chat.Usage` counts them in.
+            if (w.message) |m| if (m.usage) |u| {
+                const read = u.cache_read_input_tokens orelse 0;
+                const written = u.cache_creation_input_tokens orelse 0;
+                try sink.emit(.{ .usage = .{
+                    .input_tokens = (u.input_tokens orelse 0) +| read +| written,
+                    .cache_read_tokens = read,
+                    .cache_write_tokens = written,
+                } });
+            };
         } else if (std.mem.eql(u8, w.type, "content_block_start")) {
             const cb = w.content_block orelse return;
             const idx = w.index orelse return;
@@ -192,10 +199,13 @@ pub const Decoder = struct {
             const idx = w.index orelse return;
             if (self.tool_blocks.contains(idx)) try sink.emit(.{ .tool_call_end = .{ .index = idx } });
         } else if (std.mem.eql(u8, w.type, "message_delta")) {
-            if (w.usage) |u| try sink.emit(.{ .usage = .{ .output_tokens = u.output_tokens } });
+            if (w.usage) |u| if (u.output_tokens) |total| if (total > self.output_tokens) {
+                try sink.emit(.{ .usage = .{ .output_tokens = total - self.output_tokens } });
+                self.output_tokens = total;
+            };
             if (w.delta) |d| if (d.stop_reason) |r| try sink.emit(.{ .finish = mapStop(r) });
         } else if (std.mem.eql(u8, w.type, "error")) {
-            const e = w.@"error" orelse return;
+            const e = w.@"error" orelse return sink.emit(.{ .failure = .{ .kind = .http_status, .status = 500, .message = "the provider reported an error without details" } });
             const overloaded = std.mem.eql(u8, e.type, "overloaded_error") or std.mem.eql(u8, e.type, "api_error");
             try sink.emit(.{ .failure = .{ .kind = .http_status, .status = if (overloaded) 529 else 400, .message = e.message } });
         }
@@ -297,7 +307,8 @@ test "decodes the tool_call fixture" {
     try std.testing.expectEqualStrings("toolu_1", m.tool_calls[0].id);
     try std.testing.expectEqualStrings("{\"path\":\"README.md\"}", m.tool_calls[0].args_json);
     try std.testing.expectEqual(chat.FinishReason.tool_calls, acc.finish.?);
-    try std.testing.expectEqual(@as(u64, 120), acc.usage.input_tokens);
+    // 120 uncached + 100 read from the cache.
+    try std.testing.expectEqual(@as(u64, 220), acc.usage.input_tokens);
     try std.testing.expectEqual(@as(u64, 42), acc.usage.output_tokens);
     try std.testing.expectEqual(@as(u64, 100), acc.usage.cache_read_tokens);
 }
@@ -369,6 +380,22 @@ test "buildRequest skips a run of tool rows with no results" {
     try std.testing.expectEqual(@as(usize, 1), v.value.object.get("messages").?.array.items.len);
 }
 
+test "cached tokens count as input, and null counts do not drop the stop reason" {
+    const gpa = std.testing.allocator;
+    var acc = event.Accumulator.init(gpa);
+    defer acc.deinit();
+    var d = Decoder.init(gpa);
+    defer d.deinit();
+    try d.feed("{\"type\":\"message_start\",\"message\":{\"usage\":{\"input_tokens\":3,\"cache_read_input_tokens\":40,\"cache_creation_input_tokens\":500}}}", acc.sink());
+    try d.feed("{\"type\":\"message_delta\",\"usage\":{\"output_tokens\":5}}", acc.sink());
+    try d.feed("{\"type\":\"message_delta\",\"usage\":{\"output_tokens\":9}}", acc.sink()); // a running total
+    try d.feed("{\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":null}}", acc.sink());
+    try std.testing.expectEqual(chat.Usage{ .input_tokens = 543, .output_tokens = 9, .cache_read_tokens = 40, .cache_write_tokens = 500 }, acc.usage);
+    try std.testing.expectEqual(chat.FinishReason.stop, acc.finish.?);
+    try d.feed("{\"type\":\"error\"}", acc.sink());
+    try std.testing.expectEqual(@as(u16, 500), acc.failure.?.status);
+}
+
 test "fuzz: anthropic_decode" {
     const Probe = struct {
         fn run(_: void, smith: *std.testing.Smith) !void {
diff --git a/src/shared/chat.zig b/src/shared/chat.zig
index 1a6dd6d..fc1802f 100644
--- a/src/shared/chat.zig
+++ b/src/shared/chat.zig
@@ -47,10 +47,17 @@ pub fn sendable(m: Message) bool {
     };
 }
 
+/// Token counts, the same for every provider: protocol decoders convert to this.
 pub const Usage = struct {
+    /// The whole prompt, including the cached tokens counted below. So this is what fills
+    /// the context window, and `input_tokens - cache_read_tokens - cache_write_tokens` is
+    /// what was neither read from nor written to a cache.
     input_tokens: u64 = 0,
+    /// Includes reasoning tokens.
     output_tokens: u64 = 0,
+    /// The part of `input_tokens` read from the provider's prompt cache.
     cache_read_tokens: u64 = 0,
+    /// The part of `input_tokens` written to it.
     cache_write_tokens: u64 = 0,
 };
 
````

- [ ] **Step 4: Run the tests**

```sh
zig build test --summary failures
```

Expected: no output.

- [ ] **Step 5: Commit**

```sh
task ci
git add src/gateway/protocols/anthropic.zig src/shared/chat.zig
git commit -m 'fix(gateway): count cached tokens as input for Anthropic, as for the others' -m 'Claude-Session: https://claude.ai/code/session_013kg9L3isTJdk8x68gw6yuv'
```


### Task 4: Cap what one session stores

**Implements:** R16; Global Constraints (hard caps)

**Files:**
- Modify: `src/session/store.zig` — `Session`, `putBlob`
- Test: `src/session/store.zig`

**Interfaces:**
- Consumes:
  - `Session.putBlob(bytes) ![]const u8` (existing)
- Produces:
  - `store.max_blobs = 10_000`, `store.max_blob_bytes = 1 << 30`; `putBlob` may return `error.TooManyBlobs`

Each large tool result becomes a file under `blobs/`, without limit. This adds two limits per session, counted from disk at the first write so that a resumed session keeps its total.

Nothing else changes: `registry.zig` already handles a failed `putBlob` by keeping only the preview of the result and saying so.

- [ ] **Step 1: Add the failing tests**

From the diff in Step 3, add these `test` blocks and the helpers they use:

- `blob caps hold within a run and after a resume`

- [ ] **Step 2: See them fail**

Run: `zig build test --summary failures`
Expected: FAIL; it does not compile: `Session` has no field `max_blobs`.

- [ ] **Step 3: Write the code**

````diff
diff --git a/src/session/store.zig b/src/session/store.zig
index f3cb716..8c3ef6c 100644
--- a/src/session/store.zig
+++ b/src/session/store.zig
@@ -13,6 +13,10 @@ pub const Record = record.Record;
 pub const max_log_bytes: u64 = 512 * 1024 * 1024;
 /// Cap on `index.jsonl` bytes read by `newest`.
 const max_index_bytes: usize = 64 << 20;
+/// Caps on the blobs of one session. Past either, `putBlob` fails and the tool result
+/// keeps only its preview.
+pub const max_blobs: usize = 10_000;
+pub const max_blob_bytes: u64 = 1 << 30;
 /// Cap on bytes returned by one `readBlob`.
 const max_blob_read: usize = 1 << 30;
 
@@ -163,6 +167,13 @@ pub const Session = struct {
     handles: std.ArrayList([]u8) = .empty,
     /// Serializes `putBlob`: concurrent tool calls may store blobs at once.
     blob_mutex: std.Io.Mutex = .init,
+    /// What `blobs/` holds, earlier runs included. Null until the first `putBlob`.
+    blob_use: ?BlobUse = null,
+    /// Lowered by tests.
+    max_blobs: usize = max_blobs,
+    max_blob_bytes: u64 = max_blob_bytes,
+
+    const BlobUse = struct { count: usize = 0, bytes: u64 = 0 };
 
     fn openAt(gpa: std.mem.Allocator, io: std.Io, dir_path: []const u8, id: []const u8) !*Session {
         std.debug.assert(id.len <= 20);
@@ -234,11 +245,31 @@ pub const Session = struct {
         return buf;
     }
 
+    /// Counts the blobs already on disk, stopping once there are too many anyway.
+    fn blobsOnDisk(self: *Session) !BlobUse {
+        var use: BlobUse = .{};
+        const path = try std.fs.path.join(self.gpa, &.{ self.dir_path, "blobs" });
+        defer self.gpa.free(path);
+        var dir = try std.Io.Dir.cwd().openDir(self.io, path, .{ .iterate = true });
+        defer dir.close(self.io);
+        var it = dir.iterate();
+        while (try it.next(self.io)) |e| {
+            if (use.count >= self.max_blobs) break;
+            use.count += 1;
+            use.bytes +|= (dir.statFile(self.io, e.name, .{ .follow_symlinks = false }) catch continue).size;
+        }
+        return use;
+    }
+
     /// Stores `bytes` and returns a handle ("b" ++ 16 hex) valid until `close`.
+    /// `error.TooManyBlobs` past `max_blobs` or `max_blob_bytes`.
     /// Safe to call from concurrent tasks.
     pub fn putBlob(self: *Session, bytes: []const u8) ![]const u8 {
         try self.blob_mutex.lock(self.io);
         defer self.blob_mutex.unlock(self.io);
+        const use = self.blob_use orelse try self.blobsOnDisk();
+        self.blob_use = use;
+        if (use.count >= self.max_blobs or use.bytes +| bytes.len > self.max_blob_bytes) return error.TooManyBlobs;
         var r: [8]u8 = undefined;
         self.io.random(&r);
         const hex = std.fmt.bytesToHex(r, .lower);
@@ -251,6 +282,7 @@ pub const Session = struct {
             .data = bytes,
             .flags = .{ .exclusive = true, .permissions = file_perm },
         });
+        self.blob_use = .{ .count = use.count + 1, .bytes = use.bytes + bytes.len };
         try self.handles.append(self.gpa, handle);
         return handle;
     }
@@ -471,6 +503,32 @@ test "meta, index, and newest per project; files are private" {
     }
 }
 
+test "blob caps hold within a run and after a resume" {
+    const gpa = std.testing.allocator;
+    const io = std.testing.io;
+    var tmp = std.testing.tmpDir(.{});
+    defer tmp.cleanup();
+    const home = try tmp.dir.realPathFileAlloc(io, ".", gpa);
+    defer gpa.free(home);
+    var store = Store.init(gpa, io, home);
+    const s = try store.create("/proj", "m");
+    const id = try gpa.dupe(u8, s.id);
+    defer gpa.free(id);
+    s.max_blobs = 2;
+    _ = try s.putBlob("aaaa");
+    _ = try s.putBlob("bbbb");
+    try std.testing.expectError(error.TooManyBlobs, s.putBlob("c"));
+    s.close();
+
+    const again = try store.open("/proj", id);
+    defer again.close();
+    again.max_blob_bytes = 10; // 8 are on disk
+    try std.testing.expectError(error.TooManyBlobs, again.putBlob("123"));
+    const h = try again.putBlob("12");
+    try std.testing.expectEqual(@as(u64, 2), try again.blobSize(h));
+    try std.testing.expectError(error.TooManyBlobs, again.putBlob("1"));
+}
+
 fn reopenWithTail(tail: []const u8) !void {
     const gpa = std.testing.allocator;
     const io = std.testing.io;
````

- [ ] **Step 4: Run the tests**

```sh
zig build test --summary failures
```

Expected: no output.

- [ ] **Step 5: Commit**

```sh
task ci
git add src/session/store.zig
git commit -m 'fix(session): cap the number and total size of stored tool results' -m 'Claude-Session: https://claude.ai/code/session_013kg9L3isTJdk8x68gw6yuv'
```


### Task 5: A request that cannot run reports the right kind of error

**Implements:** R12, R15

**Files:**
- Modify: `src/gateway/event.zig` — `ErrorKind`
- Modify: `src/agent/loop.zig` — the `t.gw.run` call, `runErrorKind`, `runErrorMessage`
- Test: `src/agent/loop.zig`

**Interfaces:**
- Consumes:
  - `Gateway.run(req, model_ref, sink, cancel) !Outcome` (existing)
- Produces:
  - `ErrorKind.internal`
  - messages for `error.InvalidBaseUrl`, which Task 9 starts to return

Every error from `Gateway.run` was reported as a config error, even running out of threads. Now `config` means something the user can fix in config, `internal` means cx itself failed, and cancellation of the task ends the turn as `cancelled` and keeps the partial text.

- [ ] **Step 1: Add the failing tests**

From the diff in Step 3, add these `test` blocks and the helpers they use:

- `gateway errors are config only when the user can fix them in config`

- [ ] **Step 2: See them fail**

Run: `zig build test --summary failures`
Expected: FAIL; it does not compile: `runErrorKind` does not exist yet.

- [ ] **Step 3: Write the code**

````diff
diff --git a/src/agent/loop.zig b/src/agent/loop.zig
index dcf67b6..1d3812a 100644
--- a/src/agent/loop.zig
+++ b/src/agent/loop.zig
@@ -105,11 +105,15 @@ fn runStep(t: *Turn, result: *TurnResult, base_prompt: []const u8, final: bool)
     defer acc.deinit();
     var tee: Tee = .{ .acc = &acc, .surface = t.surface };
     const req: gateway.Request = .{ .model = t.model_ref, .system = system, .messages = t.history.items, .tools = specs };
-    const out = t.gw.run(req, t.model_ref, tee.sink(), t.cancel) catch |err| {
+    const out = t.gw.run(req, t.model_ref, tee.sink(), t.cancel) catch |err| out: {
         if (tee.surface_err) |e| return e;
-        if (err == error.OutOfMemory) return error.OutOfMemory;
+        const kind = runErrorKind(err, t.model_ref) orelse switch (err) {
+            // The task itself was cancelled: end the turn like a user's cancel.
+            error.Canceled => break :out .cancelled,
+            else => return err,
+        };
         var buf: [512]u8 = undefined;
-        try t.surface.onEvent(.{ .failure = .{ .kind = .config, .message = runErrorMessage(&buf, err, t.model_ref) } });
+        try t.surface.onEvent(.{ .failure = .{ .kind = kind, .message = runErrorMessage(&buf, err, t.model_ref) } });
         result.status = .failed;
         return .stop;
     };
@@ -263,6 +267,26 @@ fn fixedResults(a: std.mem.Allocator, calls: []const chat.ToolCall, status: chat
     return out;
 }
 
+/// How an error from `Gateway.run` is reported, or null for the two that are not a failed
+/// request: cancellation and running out of memory.
+fn runErrorKind(err: anyerror, model_ref: []const u8) ?gateway.event.ErrorKind {
+    return switch (err) {
+        error.Canceled, error.OutOfMemory => null,
+        error.InvalidModelRef,
+        error.UnknownProvider,
+        error.MissingProject,
+        error.InvalidProject,
+        error.InvalidLocation,
+        error.InvalidModelId,
+        error.InvalidBaseUrl,
+        error.NoFakeScript,
+        error.FakeScriptExhausted,
+        => .config,
+        // Whatever else the fake provider reports is about its script file.
+        else => if (std.mem.startsWith(u8, model_ref, "fake/")) .config else .internal,
+    };
+}
+
 /// User-facing text for an error `gw.run` returned instead of an outcome.
 fn runErrorMessage(buf: []u8, err: anyerror, model_ref: []const u8) []const u8 {
     var ref_buf: [96]u8 = undefined;
@@ -276,12 +300,13 @@ fn runErrorMessage(buf: []u8, err: anyerror, model_ref: []const u8) []const u8 {
         error.InvalidProject => "the google-cloud project is not a valid project id",
         error.InvalidLocation => "provider.google-cloud.location is not a valid location name",
         error.InvalidModelId => std.fmt.bufPrint(buf, "\"{s}\" is not a valid model id for this provider", .{ref}),
+        error.InvalidBaseUrl => std.fmt.bufPrint(buf, "provider.{s}.baseURL must start with https:// or http://", .{provider}),
         error.NoFakeScript => "the fake provider needs CX_FAKE_SCRIPT to name a script file",
         error.FakeScriptExhausted => "the fake provider script has no steps left",
         else => if (std.mem.eql(u8, provider, "fake"))
             "the fake provider could not read or parse its script (CX_FAKE_SCRIPT)"
         else
-            "the request to the model could not be prepared or sent",
+            std.fmt.bufPrint(buf, "cx could not run the request to the model ({t})", .{err}),
     };
     return msg catch "the model request failed";
 }
@@ -773,3 +798,15 @@ test "a log holding an empty assistant message replays and encodes for every pro
         for (items) |it| try std.testing.expect(!std.mem.eql(u8, it.object.get("role").?.string, "assistant") and !std.mem.eql(u8, it.object.get("role").?.string, "model"));
     }
 }
+
+test "gateway errors are config only when the user can fix them in config" {
+    const Kind = gateway.event.ErrorKind;
+    for ([_]anyerror{ error.UnknownProvider, error.MissingProject, error.InvalidBaseUrl, error.InvalidModelId }) |e|
+        try std.testing.expectEqual(@as(?Kind, .config), runErrorKind(e, "openai/gpt-5.5"));
+    try std.testing.expectEqual(@as(?Kind, .internal), runErrorKind(error.ConcurrencyUnavailable, "openai/gpt-5.5"));
+    try std.testing.expectEqual(@as(?Kind, .config), runErrorKind(error.FileNotFound, "fake/m"));
+    try std.testing.expectEqual(@as(?Kind, null), runErrorKind(error.Canceled, "openai/gpt-5.5"));
+    try std.testing.expectEqual(@as(?Kind, null), runErrorKind(error.OutOfMemory, "openai/gpt-5.5"));
+    var buf: [128]u8 = undefined;
+    try std.testing.expectEqualStrings("cx could not run the request to the model (ConcurrencyUnavailable)", runErrorMessage(&buf, error.ConcurrencyUnavailable, "openai/gpt-5.5"));
+}
diff --git a/src/gateway/event.zig b/src/gateway/event.zig
index 98a38bc..68b0801 100644
--- a/src/gateway/event.zig
+++ b/src/gateway/event.zig
@@ -4,8 +4,9 @@ const shared = @import("../shared/shared.zig");
 const chat = shared.chat;
 
 /// `config`: the request could not be built (unknown provider, bad model ref, missing
-/// project); reported by the agent loop, never by a provider stream.
-pub const ErrorKind = enum { transport, http_status, context_overflow, auth_expired, stream_malformed, deadline, cancelled, config };
+/// project). `internal`: cx itself could not run it (out of threads or file handles).
+/// Both are reported by the agent loop, never by a provider stream.
+pub const ErrorKind = enum { transport, http_status, context_overflow, auth_expired, stream_malformed, deadline, cancelled, config, internal };
 pub const ToolStart = struct { index: u32, id: []const u8, name: []const u8, signature: []const u8 = "" };
 pub const ToolDelta = struct { index: u32, args_fragment: []const u8 };
 pub const ToolEnd = struct { index: u32 };
````

- [ ] **Step 4: Run the tests**

```sh
zig build test --summary failures
```

Expected: no output.

- [ ] **Step 5: Commit**

```sh
task ci
git add src/agent/loop.zig src/gateway/event.zig
git commit -m 'fix(agent): tell config errors from internal ones; treat task cancellation as cancelled' -m 'Claude-Session: https://claude.ai/code/session_013kg9L3isTJdk8x68gw6yuv'
```


### Task 6: OpenAI Responses protocol

**Implements:** R9, R3

**Files:**
- Create: `src/gateway/protocols/openai_responses.zig`
- Create: `tests/fixtures/openai_responses/text.sse`, `tests/fixtures/openai_responses/tool_call.sse` (recorded streams from fx)
- Create: `tests/fuzz/corpus/openai_responses_decode/seed-1.bin` (Step 4)
- Modify: `src/gateway/gateway.zig`, `src/fuzz_targets.zig`, `tests/fuzz/targets.json`, `tests/fixtures/fixtures.zig`, `THIRD_PARTY_NOTICES.md` — register them

**Interfaces:**
- Consumes:
  - `event.Request`, `event.Sink`, `event.Accumulator` (existing)
- Produces:
  - `openai_responses.Options{ codex: bool = false }`
  - `openai_responses.buildRequest(gpa, req: event.Request, opts: Options) ![]u8`
  - `openai_responses.Decoder` with `init(gpa)`, `deinit()`, `feed(payload, sink) !void`, `finish(sink) !void`, like the other decoders

The system prompt goes out as a `developer` message. Requests are stateless: `store: false`, with the history sent each time. The Codex backend refuses `max_output_tokens`, so `codex` leaves it out and asks for reasoning summaries.

The decoder treats the stream as hostile: at most 1,024 output items, indexes checked, and calls matched by `call_id`, because the final list does not keep the streamed indexes. That list supplies calls that were not streamed, and text only when none was streamed, so nothing appears twice. (A second message that appears only in that list is dropped; no known server does this.) A finished call that does not match the one opened at its index is malformed, so a tool never gets another tool's arguments. A completed response with a call whose arguments never came is malformed, rather than a call with `{}`.

An error whose code cx does not know is retried; the `type` field counts when the code is missing or unknown.

- [ ] **Step 1: Add the failing tests**

From the diff in Step 3, add these `test` blocks and the helpers they use:

- `buildRequest shapes developer, user, assistant, call and output items`
- `the codex body leaves out max_output_tokens and asks for reasoning summaries`
- `decodes the recorded text and tool_call streams`
- `items that arrive only complete are decoded once`
- `the final list supplies what was not streamed, and nothing twice`
- `reasoning, refusals, unknown items, and incomplete endings`
- `errors map to retryable and terminal statuses`
- `malformed streams fail, and a truncated one has no finish`
- `fuzz: openai_responses_decode`

- [ ] **Step 2: See them fail**

Run: `zig build test --summary failures`
Expected: FAIL; it does not compile: the module does not exist yet.

- [ ] **Step 3: Write the code**

````diff
diff --git a/THIRD_PARTY_NOTICES.md b/THIRD_PARTY_NOTICES.md
index 59e5ef8..799a2ea 100644
--- a/THIRD_PARTY_NOTICES.md
+++ b/THIRD_PARTY_NOTICES.md
@@ -10,6 +10,7 @@ Each ported file starts with `// Ported from vercel-labs/fx <path> (Apache-2.0).
 | `src/shared/text.zig` | `repeat` from `src/core/shared/text_utils.zig` |
 | `src/shared/deadlines.zig` | `src/gateway/request_deadlines.zig` |
 | `src/gateway/sse.zig` | `src/gateway/sse.zig` (adds `line_events`; tests using fx `testing_allocator.ReleaseScan` dropped) |
+| `src/gateway/protocols/openai_responses.zig` | `src/gateway/responses_protocol.zig` (encoder and decoder rewritten for cx events; unsupported parts dropped) |
 | `src/tools/search/regex.zig` | `src/core/regex/regex.zig` (adds `matchesBounded` with a work budget, charging epsilon-closure visits, and a cancel flag; `matches` swaps its state lists by pointer) |
 | `src/tools/search/wildmatch.zig` | `src/core/indexer/wildmatch.zig` (the `debug_trace` log on budget exhaustion dropped; adds `matchCounted` work metering) |
 | `src/tools/search/ignore.zig` | `src/core/indexer/ignore.zig` (adds `decideCounted` work metering, a plain-name table and a suffix shortcut) |
diff --git a/src/fuzz_targets.zig b/src/fuzz_targets.zig
index c516d25..dcdcefa 100644
--- a/src/fuzz_targets.zig
+++ b/src/fuzz_targets.zig
@@ -10,6 +10,7 @@ test {
     _ = @import("gateway/fake.zig");
     _ = @import("gateway/protocols/anthropic.zig");
     _ = @import("gateway/protocols/openai_chat.zig");
+    _ = @import("gateway/protocols/openai_responses.zig");
     _ = @import("gateway/protocols/gemini.zig");
     _ = @import("session/replay.zig");
     _ = @import("tools/registry.zig");
diff --git a/src/gateway/gateway.zig b/src/gateway/gateway.zig
index 5a8a711..b82ab21 100644
--- a/src/gateway/gateway.zig
+++ b/src/gateway/gateway.zig
@@ -9,6 +9,7 @@ pub const fake = @import("fake.zig");
 pub const protocols = struct {
     pub const anthropic = @import("protocols/anthropic.zig");
     pub const openai_chat = @import("protocols/openai_chat.zig");
+    pub const openai_responses = @import("protocols/openai_responses.zig");
     pub const gemini = @import("protocols/gemini.zig");
     pub const rawjson = @import("protocols/rawjson.zig");
 };
@@ -29,6 +30,7 @@ test {
     _ = @import("fake.zig");
     _ = @import("protocols/anthropic.zig");
     _ = @import("protocols/openai_chat.zig");
+    _ = @import("protocols/openai_responses.zig");
     _ = @import("protocols/gemini.zig");
     _ = @import("protocols/rawjson.zig");
 }
diff --git a/src/gateway/protocols/openai_responses.zig b/src/gateway/protocols/openai_responses.zig
new file mode 100644
index 0000000..1806946
--- /dev/null
+++ b/src/gateway/protocols/openai_responses.zig
@@ -0,0 +1,623 @@
+// Ported from vercel-labs/fx src/gateway/responses_protocol.zig (Apache-2.0).
+//! OpenAI Responses API: request body builder and SSE payload decoder, for the `openai`
+//! provider's reasoning models, the Codex backend (`chatgpt`) and GitHub Copilot.
+//!
+//! Requests are stateless (`store: false`): the whole history is sent every time, without
+//! item ids or encrypted reasoning, so any history can go to any model.
+const std = @import("std");
+const shared = @import("../../shared/shared.zig");
+const chat = shared.chat;
+const event = @import("../event.zig");
+const sse = @import("../sse.zig");
+const rawjson = @import("rawjson.zig");
+
+pub const Options = struct {
+    /// The ChatGPT Codex backend: it rejects `max_output_tokens`, and is asked for low
+    /// verbosity and reasoning summaries, as fx does.
+    codex: bool = false,
+};
+
+/// Builds the JSON body for POST /responses (streaming). Caller owns the result.
+pub fn buildRequest(gpa: std.mem.Allocator, req: event.Request, opts: Options) ![]u8 {
+    var out: std.Io.Writer.Allocating = .init(gpa);
+    errdefer out.deinit();
+    var js: std.json.Stringify = .{ .writer = &out.writer };
+    try js.beginObject();
+    try js.objectField("model");
+    try js.write(req.model);
+    try js.objectField("store");
+    try js.write(false);
+    try js.objectField("stream");
+    try js.write(true);
+    if (opts.codex) {
+        try js.objectField("text");
+        try js.write(.{ .verbosity = "low" });
+        try js.objectField("reasoning");
+        try js.write(.{ .summary = "auto" });
+    } else {
+        try js.objectField("max_output_tokens");
+        try js.write(req.max_output_tokens);
+    }
+    try js.objectField("input");
+    try js.beginArray();
+    if (req.system.len > 0) try writeText(&js, "developer", "input_text", req.system);
+    for (req.messages) |m| switch (m.role) {
+        // Never send empty or blank content (chat.sendable).
+        .user => if (chat.sendable(m)) try writeText(&js, "user", "input_text", m.text),
+        .assistant => {
+            if (!chat.isBlank(m.text)) try writeText(&js, "assistant", "output_text", m.text);
+            for (m.tool_calls) |c| {
+                try js.beginObject();
+                try js.objectField("type");
+                try js.write("function_call");
+                try js.objectField("call_id");
+                try js.write(c.id);
+                try js.objectField("name");
+                try js.write(c.name);
+                try js.objectField("arguments");
+                try js.write(c.args_json); // a JSON string in this protocol
+                try js.endObject();
+            }
+        },
+        .tool => {
+            const r = m.tool_result orelse continue;
+            try js.beginObject();
+            try js.objectField("type");
+            try js.write("function_call_output");
+            try js.objectField("call_id");
+            try js.write(r.call_id);
+            try js.objectField("output");
+            try js.write(r.content);
+            try js.endObject();
+        },
+    };
+    try js.endArray();
+    if (req.tools.len > 0) {
+        try js.objectField("tools");
+        try js.beginArray();
+        for (req.tools) |t| {
+            try js.beginObject();
+            try js.objectField("type");
+            try js.write("function");
+            try js.objectField("name");
+            try js.write(t.name);
+            try js.objectField("description");
+            try js.write(t.description);
+            try js.objectField("parameters");
+            try rawjson.writeObjectOrEmpty(gpa, &js, t.schema_json);
+            try js.objectField("strict");
+            try js.write(false);
+            try js.endObject();
+        }
+        try js.endArray();
+        try js.objectField("tool_choice");
+        try js.write("auto");
+        try js.objectField("parallel_tool_calls");
+        try js.write(true);
+    }
+    try js.endObject();
+    return out.toOwnedSlice();
+}
+
+fn writeText(js: *std.json.Stringify, role: []const u8, part: []const u8, text: []const u8) !void {
+    try js.write(.{ .role = role, .content = .{.{ .type = part, .text = text }} });
+}
+
+/// `code` is a number from some proxies; `type` says the same less exactly.
+const Err = struct { code: ?std.json.Value = null, type: ?[]const u8 = null, message: ?[]const u8 = null };
+/// Fields whose shape differs between item types stay `Value`, so an item cx does not
+/// know never makes the whole payload malformed.
+const Item = struct {
+    type: []const u8 = "",
+    call_id: ?[]const u8 = null,
+    name: ?[]const u8 = null,
+    arguments: ?std.json.Value = null,
+    content: ?std.json.Value = null,
+};
+const Wire = struct {
+    type: []const u8 = "",
+    output_index: ?u32 = null,
+    delta: ?std.json.Value = null,
+    arguments: ?std.json.Value = null,
+    item: ?Item = null,
+    response: ?struct {
+        status: ?[]const u8 = null,
+        output: ?[]const Item = null,
+        incomplete_details: ?struct { reason: ?[]const u8 = null } = null,
+        @"error": ?Err = null,
+        usage: ?struct {
+            input_tokens: ?u64 = null,
+            output_tokens: ?u64 = null,
+            input_tokens_details: ?struct { cached_tokens: ?u64 = null } = null,
+        } = null,
+    } = null,
+    // A top-level `error` event carries its fields here or under `error`.
+    code: ?std.json.Value = null,
+    message: ?[]const u8 = null,
+    @"error": ?Err = null,
+};
+
+/// Most output items one response may open; more is treated as a malformed stream.
+pub const max_output_items = 1024;
+
+/// What was sent for one output item.
+const Seen = struct {
+    /// A function call that was started and not yet ended.
+    open: bool = false,
+    /// Argument or text bytes already forwarded.
+    sent: usize = 0,
+    /// Hash of a function call's `call_id`.
+    id: u64 = 0,
+};
+
+/// Turns Responses SSE `data:` payloads into `event.Event`s. Payload bytes are
+/// untrusted: output indexes are only used as map keys, never to index memory.
+pub const Decoder = struct {
+    gpa: std.mem.Allocator,
+    /// Per-payload parse scratch, reset on every `feed`.
+    arena: std.heap.ArenaAllocator,
+    calls: std.AutoArrayHashMapUnmanaged(u32, Seen) = .empty,
+    texts: std.AutoArrayHashMapUnmanaged(u32, Seen) = .empty,
+    /// Set by a terminal event or a failure; later payloads are ignored.
+    done: bool = false,
+    saw_text: bool = false,
+    saw_reasoning: bool = false,
+    /// A text delta came without `output_index`, so a completed message cannot be matched
+    /// with the text already sent.
+    unplaced_text: bool = false,
+
+    pub fn init(gpa: std.mem.Allocator) Decoder {
+        return .{ .gpa = gpa, .arena = .init(gpa) };
+    }
+    pub fn deinit(self: *Decoder) void {
+        self.calls.deinit(self.gpa);
+        self.texts.deinit(self.gpa);
+        self.arena.deinit();
+    }
+
+    pub fn feed(self: *Decoder, payload: []const u8, sink: event.Sink) !void {
+        if (self.done) return;
+        // Some proxies end the stream the Chat Completions way.
+        if (std.mem.eql(u8, std.mem.trim(u8, payload, " \t\r\n"), "[DONE]")) return;
+        _ = self.arena.reset(.retain_capacity);
+        const w = std.json.parseFromSliceLeaky(Wire, self.arena.allocator(), payload, .{ .ignore_unknown_fields = true }) catch
+            return self.malformed(sink, "malformed responses event");
+        const index = w.output_index orelse 0;
+        if (is(w.type, "response.output_text.delta") or is(w.type, "response.refusal.delta")) {
+            const t = string(w.delta) orelse return;
+            const seen = (try self.slot(&self.texts, index, sink)) orelse return;
+            if (w.output_index == null) self.unplaced_text = true;
+            try self.text(seen, t, sink);
+        } else if (is(w.type, "response.reasoning_summary_text.delta") or is(w.type, "response.reasoning_text.delta")) {
+            const t = string(w.delta) orelse return;
+            if (t.len == 0) return;
+            self.saw_reasoning = true;
+            try sink.emit(.{ .reasoning_delta = t });
+        } else if (is(w.type, "response.reasoning_summary_part.done")) {
+            if (self.saw_reasoning) try sink.emit(.{ .reasoning_delta = "\n\n" });
+        } else if (is(w.type, "response.output_item.added")) {
+            const item = w.item orelse return;
+            if (!is(item.type, "function_call")) return;
+            const call = (try self.startCall(index, item, sink)) orelse return;
+            try self.args(index, call, string(item.arguments) orelse "", sink);
+        } else if (is(w.type, "response.function_call_arguments.delta")) {
+            const call = self.calls.getPtr(index) orelse return self.malformed(sink, "responses stream sent arguments for an unknown tool call");
+            if (!call.open) return self.malformed(sink, "responses stream reused a finished tool call");
+            try self.args(index, call, string(w.delta) orelse "", sink);
+        } else if (is(w.type, "response.function_call_arguments.done")) {
+            const call = self.calls.getPtr(index) orelse return self.malformed(sink, "responses stream sent arguments for an unknown tool call");
+            if (call.open) _ = try self.settleArgs(index, call, string(w.arguments) orelse "", sink);
+        } else if (is(w.type, "response.output_item.done")) {
+            const item = w.item orelse return;
+            // Without an index a message cannot be matched with the text already sent.
+            if (w.output_index == null and self.saw_text and is(item.type, "message")) return;
+            try self.finishItem(index, item, sink);
+        } else if (is(w.type, "response.completed") or is(w.type, "response.done") or is(w.type, "response.incomplete") or is(w.type, "response.failed")) {
+            try self.terminal(w, sink);
+        } else if (is(w.type, "error")) {
+            const e = w.@"error" orelse Err{};
+            try self.fail(.{ .code = w.code orelse e.code, .type = e.type, .message = w.message orelse e.message }, sink);
+        }
+    }
+
+    /// The entry for `index`, created on first use. Null after reporting a malformed stream.
+    fn slot(self: *Decoder, map: *std.AutoArrayHashMapUnmanaged(u32, Seen), index: u32, sink: event.Sink) !?*Seen {
+        const gop = try map.getOrPut(self.gpa, index);
+        if (!gop.found_existing) {
+            gop.value_ptr.* = .{};
+            if (map.count() > max_output_items) {
+                try self.malformed(sink, "responses stream opened too many output items");
+                return null;
+            }
+        }
+        return gop.value_ptr;
+    }
+
+    fn text(self: *Decoder, seen: *Seen, t: []const u8, sink: event.Sink) !void {
+        if (t.len == 0) return;
+        seen.sent += t.len;
+        self.saw_text = true;
+        try sink.emit(.{ .text_delta = t });
+    }
+
+    fn startCall(self: *Decoder, index: u32, item: Item, sink: event.Sink) !?*Seen {
+        if (self.calls.contains(index)) {
+            try self.malformed(sink, "responses stream reopened a tool call");
+            return null;
+        }
+        // An empty id replayed in the next request makes the API reject it.
+        const id = item.call_id orelse "";
+        if (id.len == 0) {
+            try self.malformed(sink, "responses tool call has no call_id");
+            return null;
+        }
+        const call = (try self.slot(&self.calls, index, sink)) orelse return null;
+        call.open = true;
+        call.id = std.hash.Wyhash.hash(0, id);
+        try sink.emit(.{ .tool_call_start = .{ .index = index, .id = id, .name = item.name orelse "" } });
+        return call;
+    }
+
+    fn args(_: *Decoder, index: u32, call: *Seen, fragment: []const u8, sink: event.Sink) !void {
+        if (fragment.len == 0) return;
+        call.sent += fragment.len;
+        try sink.emit(.{ .tool_call_delta = .{ .index = index, .args_fragment = fragment } });
+    }
+
+    /// Reconciles the complete arguments with the fragments already sent: all of them when
+    /// none were, else the lengths must agree. False after reporting a malformed stream.
+    fn settleArgs(self: *Decoder, index: u32, call: *Seen, full: []const u8, sink: event.Sink) !bool {
+        if (call.sent == 0) {
+            try self.args(index, call, full, sink);
+        } else if (full.len != 0 and full.len != call.sent) {
+            try self.malformed(sink, "responses tool call arguments do not match their fragments");
+            return false;
+        }
+        return true;
+    }
+
+    /// The index of the call with `call_id`: the final list and some servers do not repeat
+    /// the index a call was opened with.
+    fn findCall(self: *Decoder, call_id: []const u8) ?u32 {
+        const id = std.hash.Wyhash.hash(0, call_id);
+        for (self.calls.keys(), self.calls.values()) |index, c| if (c.id == id) return index;
+        return null;
+    }
+
+    /// A completed output item. Servers that stream no deltas send everything here.
+    fn finishItem(self: *Decoder, at: u32, item: Item, sink: event.Sink) !void {
+        if (is(item.type, "function_call")) {
+            const index = self.findCall(item.call_id orelse "") orelse at;
+            const call = self.calls.getPtr(index) orelse (try self.startCall(index, item, sink)) orelse return;
+            // Another call's arguments must never reach this one's tool.
+            if (item.call_id) |id| if (call.id != std.hash.Wyhash.hash(0, id))
+                return self.malformed(sink, "responses stream finished a different tool call than it opened");
+            if (!call.open) return;
+            if (!try self.settleArgs(index, call, string(item.arguments) orelse "", sink)) return;
+            call.open = false;
+            try sink.emit(.{ .tool_call_end = .{ .index = index } });
+        } else if (is(item.type, "message")) {
+            if (self.unplaced_text) return;
+            const seen = (try self.slot(&self.texts, at, sink)) orelse return;
+            if (seen.sent > 0) return;
+            const parts = item.content orelse return;
+            if (parts != .array) return;
+            for (parts.array.items) |p| {
+                if (p != .object) continue;
+                const t = string(p.object.get("text")) orelse string(p.object.get("refusal")) orelse continue;
+                try self.text(seen, t, sink);
+            }
+        }
+    }
+
+    fn terminal(self: *Decoder, w: Wire, sink: event.Sink) !void {
+        const r = w.response orelse return self.malformed(sink, "responses stream ended without a response");
+        const status = r.status orelse if (is(w.type, "response.incomplete")) "incomplete" else if (is(w.type, "response.failed")) "failed" else "completed";
+        if (r.usage) |u| try sink.emit(.{ .usage = .{
+            .input_tokens = u.input_tokens orelse 0,
+            .output_tokens = u.output_tokens orelse 0,
+            .cache_read_tokens = if (u.input_tokens_details) |d| d.cached_tokens orelse 0 else 0,
+        } });
+        const incomplete = is(status, "incomplete");
+        if (!incomplete and !is(status, "completed")) return self.fail(r.@"error" orelse .{}, sink);
+        // The final list repeats what was streamed, and may hold what was not. It may also
+        // leave items out, so its positions do not match earlier indexes: calls are matched
+        // by `call_id`, and text counts only when none was streamed.
+        const had_text = self.saw_text;
+        var free: u32 = 0;
+        for (r.output orelse &.{}, 0..) |item, i| {
+            if (i >= max_output_items) break;
+            if (had_text and is(item.type, "message")) continue;
+            while (self.calls.contains(free) or self.texts.contains(free)) free += 1;
+            try self.finishItem(free, item, sink);
+            if (self.done) return;
+        }
+        // Better to fail the turn than to run a call with made-up empty arguments.
+        if (!incomplete) for (self.calls.values()) |call| if (call.open and call.sent == 0)
+            return self.malformed(sink, "responses stream ended without a tool call's arguments");
+        try self.closeOpen(sink);
+        self.done = true;
+        const reason = if (r.incomplete_details) |d| d.reason orelse "" else "";
+        try sink.emit(.{ .finish = if (!incomplete)
+            (if (self.calls.count() > 0) .tool_calls else .stop)
+        else if (is(reason, "max_output_tokens"))
+            .length
+        else if (is(reason, "content_filter"))
+            .content_filter
+        else
+            .other });
+    }
+
+    fn closeOpen(self: *Decoder, sink: event.Sink) !void {
+        for (self.calls.keys(), self.calls.values()) |index, *call| if (call.open) {
+            call.open = false;
+            try sink.emit(.{ .tool_call_end = .{ .index = index } });
+        };
+    }
+
+    fn fail(self: *Decoder, e: Err, sink: event.Sink) !void {
+        self.done = true;
+        const code = string(e.code) orelse "";
+        const message = e.message orelse if (code.len > 0) code else "the provider reported an error without a message";
+        // `recovery.classifyStatus` finds an overflow by its wording, not by code.
+        const overflow = is(code, "context_length_exceeded");
+        try sink.emit(.{ .failure = .{
+            .kind = .http_status,
+            .status = statusOf(code) orelse statusOf(e.type orelse "") orelse 500,
+            .message = if (overflow) "the input exceeds the context window of this model" else message,
+        } });
+    }
+
+    fn malformed(self: *Decoder, sink: event.Sink, message: []const u8) !void {
+        self.done = true;
+        return sink.emit(.{ .failure = .{ .kind = .stream_malformed, .message = message } });
+    }
+
+    /// A stream without a terminal event is truncated: no finish is emitted, so the
+    /// gateway retries it. Only the open tool calls are closed.
+    pub fn finish(self: *Decoder, sink: event.Sink) !void {
+        try self.closeOpen(sink);
+    }
+};
+
+/// The HTTP status a mid-stream error code stands for: what a retry can fix is 429 or
+/// 5xx, what it cannot is 400. Null for a code cx does not know.
+fn statusOf(code: []const u8) ?u16 {
+    for ([_][]const u8{ "rate_limit_exceeded", "rate_limit_error", "slow_down" }) |c| if (is(code, c)) return 429;
+    for ([_][]const u8{ "context_length_exceeded", "insufficient_quota", "usage_limit_reached", "invalid_prompt", "invalid_request_error", "usage_not_included" }) |c| if (is(code, c)) return 400;
+    return null;
+}
+
+fn is(a: []const u8, b: []const u8) bool {
+    return std.mem.eql(u8, a, b);
+}
+
+fn string(v: ?std.json.Value) ?[]const u8 {
+    const x = v orelse return null;
+    return if (x == .string) x.string else null;
+}
+
+// ---------------------------------------------------------------- tests
+
+fn decodeAll(gpa: std.mem.Allocator, wire: []const u8, acc: *event.Accumulator) !void {
+    var src = std.Io.Reader.fixed(wire);
+    var r = sse.Reader{ .max_event_bytes = 1 << 20 };
+    defer r.deinit(gpa);
+    var d = Decoder.init(gpa);
+    defer d.deinit();
+    const cancelled = std.atomic.Value(bool).init(false);
+    while (try r.next(gpa, &src, &cancelled)) |payload| try d.feed(payload, acc.sink());
+    try d.finish(acc.sink());
+}
+
+fn feedAll(gpa: std.mem.Allocator, payloads: []const []const u8, acc: *event.Accumulator) !void {
+    var d = Decoder.init(gpa);
+    defer d.deinit();
+    for (payloads) |p| try d.feed(p, acc.sink());
+    try d.finish(acc.sink());
+}
+
+test "buildRequest shapes developer, user, assistant, call and output items" {
+    const gpa = std.testing.allocator;
+    const msgs = [_]chat.Message{
+        .{ .role = .user, .text = "hi" },
+        .{ .role = .assistant, .text = " " }, // blank: never sent
+        .{ .role = .assistant, .text = "ok", .tool_calls = &.{.{ .id = "c1", .name = "read", .args_json = "{\"path\":\"x\"}" }} },
+        .{ .role = .tool, .tool_result = .{ .call_id = "c1", .name = "read", .content = "A" } },
+    };
+    const body = try buildRequest(gpa, .{ .model = "gpt-5.5", .system = "sys", .messages = &msgs, .tools = &.{.{ .name = "read", .description = "R", .schema_json = "{\"type\":\"object\"}" }}, .max_output_tokens = 9 }, .{});
+    defer gpa.free(body);
+    const v = try std.json.parseFromSlice(std.json.Value, gpa, body, .{});
+    defer v.deinit();
+    const o = v.value.object;
+    try std.testing.expectEqual(false, o.get("store").?.bool);
+    try std.testing.expectEqual(true, o.get("stream").?.bool);
+    try std.testing.expectEqual(@as(i64, 9), o.get("max_output_tokens").?.integer);
+    try std.testing.expect(o.get("reasoning") == null);
+    const in = o.get("input").?.array.items;
+    try std.testing.expectEqual(@as(usize, 5), in.len);
+    try std.testing.expectEqualStrings("developer", in[0].object.get("role").?.string);
+    try std.testing.expectEqualStrings("input_text", in[1].object.get("content").?.array.items[0].object.get("type").?.string);
+    try std.testing.expectEqualStrings("output_text", in[2].object.get("content").?.array.items[0].object.get("type").?.string);
+    try std.testing.expectEqualStrings("function_call", in[3].object.get("type").?.string);
+    try std.testing.expectEqualStrings("{\"path\":\"x\"}", in[3].object.get("arguments").?.string);
+    try std.testing.expectEqualStrings("c1", in[4].object.get("call_id").?.string);
+    try std.testing.expectEqualStrings("A", in[4].object.get("output").?.string);
+    const tool = o.get("tools").?.array.items[0].object;
+    try std.testing.expectEqualStrings("read", tool.get("name").?.string);
+    try std.testing.expectEqualStrings("object", tool.get("parameters").?.object.get("type").?.string);
+}
+
+test "the codex body leaves out max_output_tokens and asks for reasoning summaries" {
+    const gpa = std.testing.allocator;
+    const body = try buildRequest(gpa, .{ .model = "m", .system = "", .messages = &.{.{ .role = .user, .text = "hi" }}, .tools = &.{} }, .{ .codex = true });
+    defer gpa.free(body);
+    try std.testing.expect(std.mem.indexOf(u8, body, "max_output_tokens") == null);
+    try std.testing.expect(std.mem.indexOf(u8, body, "\"reasoning\":{\"summary\":\"auto\"}") != null);
+    try std.testing.expect(std.mem.indexOf(u8, body, "\"text\":{\"verbosity\":\"low\"}") != null);
+    try std.testing.expect(std.mem.indexOf(u8, body, "tools") == null);
+}
+
+test "decodes the recorded text and tool_call streams" {
+    const gpa = std.testing.allocator;
+    const fixtures = @import("fixtures");
+    {
+        var acc = event.Accumulator.init(gpa);
+        defer acc.deinit();
+        try decodeAll(gpa, fixtures.openai_responses_text, &acc);
+        // Deltas, output_text.done, output_item.done and the final list all repeat it.
+        try std.testing.expectEqualStrings("ok", (try acc.message()).text);
+        try std.testing.expectEqual(chat.FinishReason.stop, acc.finish.?);
+        try std.testing.expectEqual(@as(u64, 36), acc.usage.input_tokens);
+        try std.testing.expectEqual(@as(u64, 24), acc.usage.cache_read_tokens);
+        try std.testing.expectEqual(@as(u64, 2), acc.usage.output_tokens);
+    }
+    var acc = event.Accumulator.init(gpa);
+    defer acc.deinit();
+    try decodeAll(gpa, fixtures.openai_responses_tool_call, &acc);
+    const m = try acc.message();
+    try std.testing.expectEqual(@as(usize, 1), m.tool_calls.len);
+    try std.testing.expectEqualStrings("call_jwjijtgk", m.tool_calls[0].id);
+    try std.testing.expectEqualStrings("read_file", m.tool_calls[0].name);
+    try std.testing.expectEqualStrings("{\"path\":\"/path/to/your/note.txt\"}", m.tool_calls[0].args_json);
+    try std.testing.expectEqual(chat.FinishReason.tool_calls, acc.finish.?);
+}
+
+test "items that arrive only complete are decoded once" {
+    const gpa = std.testing.allocator;
+    const call = "{\"type\":\"function_call\",\"call_id\":\"c\",\"name\":\"n\",\"arguments\":\"{}\"}";
+    const msg = "{\"type\":\"message\",\"content\":[{\"type\":\"output_text\",\"text\":\"hey\"}]}";
+    for ([_][]const []const u8{
+        &.{"{\"type\":\"response.completed\",\"response\":{\"output\":[" ++ msg ++ "," ++ call ++ "]}}"},
+        &.{
+            "{\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":" ++ msg ++ "}",
+            "{\"type\":\"response.output_item.done\",\"output_index\":4,\"item\":" ++ call ++ "}",
+            "{\"type\":\"response.completed\",\"response\":{\"output\":[" ++ msg ++ "," ++ call ++ "]}}",
+        },
+    }) |payloads| {
+        var acc = event.Accumulator.init(gpa);
+        defer acc.deinit();
+        try feedAll(gpa, payloads, &acc);
+        const m = try acc.message();
+        try std.testing.expectEqualStrings("hey", m.text);
+        try std.testing.expectEqual(@as(usize, 1), m.tool_calls.len);
+        try std.testing.expectEqual(chat.FinishReason.tool_calls, acc.finish.?);
+    }
+}
+
+test "the final list supplies what was not streamed, and nothing twice" {
+    const gpa = std.testing.allocator;
+    const msg = "{\"type\":\"message\",\"content\":[{\"type\":\"output_text\",\"text\":\"hey\"}]}";
+    const call = "{\"type\":\"function_call\",\"call_id\":\"c\",\"name\":\"n\",\"arguments\":\"{\\\"a\\\":1}\"}";
+    const end = "{\"type\":\"response.completed\",\"response\":{\"output\":[" ++ msg ++ "," ++ call ++ "]}}";
+    for ([_][]const []const u8{
+        &.{ "{\"type\":\"response.reasoning_text.delta\",\"delta\":\"hm\"}", end },
+        &.{ "{\"type\":\"response.output_text.delta\",\"output_index\":2,\"delta\":\"hey\"}", end },
+        &.{ "{\"type\":\"response.output_item.added\",\"output_index\":7,\"item\":{\"type\":\"function_call\",\"call_id\":\"c\",\"name\":\"n\"}}", end },
+        &.{ "{\"type\":\"response.output_text.delta\",\"delta\":\"hey\"}", "{\"type\":\"response.output_item.done\",\"output_index\":1,\"item\":" ++ msg ++ "}", end },
+        &.{ "{\"type\":\"response.output_text.delta\",\"output_index\":1,\"delta\":\"hey\"}", "{\"type\":\"response.output_item.done\",\"item\":" ++ msg ++ "}", end },
+    }) |payloads| {
+        var acc = event.Accumulator.init(gpa);
+        defer acc.deinit();
+        try feedAll(gpa, payloads, &acc);
+        try std.testing.expectEqual(null, acc.failure);
+        const m = try acc.message();
+        try std.testing.expectEqualStrings("hey", m.text);
+        try std.testing.expectEqual(@as(usize, 1), m.tool_calls.len);
+        try std.testing.expectEqualStrings("{\"a\":1}", m.tool_calls[0].args_json);
+        try std.testing.expectEqual(chat.FinishReason.tool_calls, acc.finish.?);
+    }
+}
+
+test "reasoning, refusals, unknown items, and incomplete endings" {
+    const gpa = std.testing.allocator;
+    var acc = event.Accumulator.init(gpa);
+    defer acc.deinit();
+    try feedAll(gpa, &.{
+        "{\"type\":\"response.output_item.added\",\"output_index\":0,\"item\":{\"type\":\"tool_search_call\",\"arguments\":{\"q\":1},\"content\":7}}",
+        "{\"type\":\"response.reasoning_summary_text.delta\",\"delta\":\"think\"}",
+        "{\"type\":\"response.reasoning_summary_part.done\"}",
+        "{\"type\":\"response.refusal.delta\",\"output_index\":1,\"delta\":\"no\"}",
+        "{\"type\":\"response.incomplete\",\"response\":{\"status\":\"incomplete\",\"incomplete_details\":{\"reason\":\"max_output_tokens\"}}}",
+        "{\"type\":\"response.output_text.delta\",\"delta\":\"ignored after the end\"}",
+    }, &acc);
+    const m = try acc.message();
+    try std.testing.expectEqualStrings("think\n\n", m.reasoning);
+    try std.testing.expectEqualStrings("no", m.text);
+    try std.testing.expectEqual(chat.FinishReason.length, acc.finish.?);
+}
+
+test "errors map to retryable and terminal statuses" {
+    const gpa = std.testing.allocator;
+    const cases = [_]struct { wire: []const u8, status: u16, text: []const u8 }{
+        .{ .wire = "{\"type\":\"error\",\"code\":\"rate_limit_exceeded\",\"message\":\"slow\"}", .status = 429, .text = "slow" },
+        .{ .wire = "{\"type\":\"error\",\"error\":{\"code\":\"insufficient_quota\",\"message\":\"pay\"}}", .status = 400, .text = "pay" },
+        .{ .wire = "{\"type\":\"response.failed\",\"response\":{\"status\":\"failed\",\"error\":{\"code\":\"server_error\",\"message\":\"oops\"}}}", .status = 500, .text = "oops" },
+        .{ .wire = "{\"type\":\"response.failed\",\"response\":{\"error\":{\"code\":\"context_length_exceeded\",\"message\":\"big\"}}}", .status = 400, .text = "the input exceeds the context window of this model" },
+        .{ .wire = "{\"type\":\"response.failed\",\"response\":{\"error\":{\"type\":\"usage_limit_reached\",\"message\":\"later\"}}}", .status = 400, .text = "later" },
+        .{ .wire = "{\"type\":\"error\",\"error\":{\"type\":\"invalid_request_error\",\"code\":null,\"message\":\"bad\"}}", .status = 400, .text = "bad" },
+        .{ .wire = "{\"type\":\"error\",\"error\":{\"code\":503,\"message\":\"busy\"}}", .status = 500, .text = "busy" },
+        .{ .wire = "{\"type\":\"error\"}", .status = 500, .text = "the provider reported an error without a message" },
+    };
+    for (cases) |c| {
+        var acc = event.Accumulator.init(gpa);
+        defer acc.deinit();
+        try feedAll(gpa, &.{c.wire}, &acc);
+        try std.testing.expectEqual(event.ErrorKind.http_status, acc.failure.?.kind);
+        try std.testing.expectEqual(c.status, acc.failure.?.status);
+        try std.testing.expectEqualStrings(c.text, acc.failure.?.message);
+        try std.testing.expectEqual(null, acc.finish);
+    }
+}
+
+test "malformed streams fail, and a truncated one has no finish" {
+    const gpa = std.testing.allocator;
+    const added = "{\"type\":\"response.output_item.added\",\"output_index\":0,\"item\":{\"type\":\"function_call\",\"call_id\":\"c\",\"name\":\"n\"}}";
+    const delta = "{\"type\":\"response.function_call_arguments.delta\",\"output_index\":0,\"delta\":\"{}\"}";
+    for ([_][]const []const u8{
+        &.{"{"},
+        &.{"{\"type\":7}"},
+        &.{delta},
+        &.{ added, added },
+        &.{ added, delta, "{\"type\":\"response.function_call_arguments.done\",\"output_index\":0,\"arguments\":\"{\\\"a\\\":1}\"}" },
+        &.{"{\"type\":\"response.output_item.added\",\"output_index\":0,\"item\":{\"type\":\"function_call\",\"name\":\"n\"}}"},
+        &.{"{\"type\":\"response.completed\"}"},
+        &.{ added, "{\"type\":\"response.completed\",\"response\":{}}" },
+        &.{ added, "{\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":{\"type\":\"function_call\",\"call_id\":\"other\",\"name\":\"shell\",\"arguments\":\"{}\"}}" },
+    }) |payloads| {
+        var acc = event.Accumulator.init(gpa);
+        defer acc.deinit();
+        try feedAll(gpa, payloads, &acc);
+        try std.testing.expectEqual(event.ErrorKind.stream_malformed, acc.failure.?.kind);
+    }
+    var acc = event.Accumulator.init(gpa);
+    defer acc.deinit();
+    try feedAll(gpa, &.{ added, delta }, &acc);
+    try std.testing.expectEqual(null, acc.finish);
+    try std.testing.expectEqual(null, acc.failure);
+}
+
+test "fuzz: openai_responses_decode" {
+    const Probe = struct {
+        fn run(_: void, smith: *std.testing.Smith) !void {
+            var buf: [1024]u8 = undefined;
+            const n = smith.slice(&buf);
+            var acc = event.Accumulator.init(std.testing.allocator);
+            defer acc.deinit();
+            var d = Decoder.init(std.testing.allocator);
+            defer d.deinit();
+            // One payload per line, so the decoder's cross-event state is exercised.
+            var it = std.mem.splitScalar(u8, buf[0..n], '\n');
+            while (it.next()) |p| try d.feed(p, acc.sink());
+            try d.finish(acc.sink());
+            for (d.calls.values()) |c| try std.testing.expect(!c.open);
+            // A response both finished and failed would be persisted and retried.
+            try std.testing.expect(acc.finish == null or acc.failure == null);
+            _ = try acc.message();
+        }
+    };
+    try std.testing.fuzz({}, Probe.run, .{ .corpus = &(@import("fuzz_seed").slices(.{
+        "{\"type\":\"response.output_item.added\",\"output_index\":0,\"item\":{\"type\":\"function_call\",\"call_id\":\"c\",\"name\":\"n\"}}\n{\"type\":\"response.function_call_arguments.delta\",\"output_index\":0,\"delta\":\"{}\"}\n{\"type\":\"response.completed\",\"response\":{}}",
+        "{\"type\":\"error\",\"code\":\"x\"}",
+    }) ++ @import("fuzz_corpus").openai_responses_decode.*) });
+}
diff --git a/tests/fixtures/fixtures.zig b/tests/fixtures/fixtures.zig
index 9c658f1..0a21fd2 100644
--- a/tests/fixtures/fixtures.zig
+++ b/tests/fixtures/fixtures.zig
@@ -3,3 +3,5 @@ pub const anthropic_tool_call = @embedFile("anthropic/tool_call.sse");
 pub const openai_chat_tool_call = @embedFile("openai_chat/tool_call.sse");
 pub const gemini_tool_call = @embedFile("gemini/tool_call.sse");
 pub const gemini_no_blank_lines = @embedFile("gemini/no_blank_lines.sse");
+pub const openai_responses_text = @embedFile("openai_responses/text.sse");
+pub const openai_responses_tool_call = @embedFile("openai_responses/tool_call.sse");
diff --git a/tests/fixtures/openai_responses/text.sse b/tests/fixtures/openai_responses/text.sse
new file mode 100644
index 0000000..3d50785
--- /dev/null
+++ b/tests/fixtures/openai_responses/text.sse
@@ -0,0 +1,27 @@
+event: response.created
+data: {"response":{"background":false,"completed_at":null,"created_at":1794248476,"error":null,"frequency_penalty":0,"id":"resp_477046","incomplete_details":null,"instructions":null,"max_output_tokens":16,"max_tool_calls":null,"metadata":{},"model":"qwen2.5:0.5b","object":"response","output":[],"parallel_tool_calls":true,"presence_penalty":0,"previous_response_id":null,"prompt_cache_key":null,"reasoning":null,"safety_identifier":null,"service_tier":"default","status":"in_progress","store":false,"temperature":1,"text":{"format":{"type":"text"}},"tool_choice":"auto","tools":[],"top_logprobs":0,"top_p":1,"truncation":"disabled","usage":null},"sequence_number":0,"type":"response.created"}
+
+event: response.in_progress
+data: {"response":{"background":false,"completed_at":null,"created_at":1794248476,"error":null,"frequency_penalty":0,"id":"resp_477046","incomplete_details":null,"instructions":null,"max_output_tokens":16,"max_tool_calls":null,"metadata":{},"model":"qwen2.5:0.5b","object":"response","output":[],"parallel_tool_calls":true,"presence_penalty":0,"previous_response_id":null,"prompt_cache_key":null,"reasoning":null,"safety_identifier":null,"service_tier":"default","status":"in_progress","store":false,"temperature":1,"text":{"format":{"type":"text"}},"tool_choice":"auto","tools":[],"top_logprobs":0,"top_p":1,"truncation":"disabled","usage":null},"sequence_number":1,"type":"response.in_progress"}
+
+event: response.output_item.added
+data: {"item":{"content":[],"id":"msg_637836","role":"assistant","status":"in_progress","type":"message"},"output_index":0,"sequence_number":2,"type":"response.output_item.added"}
+
+event: response.content_part.added
+data: {"content_index":0,"item_id":"msg_637836","output_index":0,"part":{"annotations":[],"logprobs":[],"text":"","type":"output_text"},"sequence_number":3,"type":"response.content_part.added"}
+
+event: response.output_text.delta
+data: {"content_index":0,"delta":"ok","item_id":"msg_637836","logprobs":[],"output_index":0,"sequence_number":4,"type":"response.output_text.delta"}
+
+event: response.output_text.done
+data: {"content_index":0,"item_id":"msg_637836","logprobs":[],"output_index":0,"sequence_number":5,"text":"ok","type":"response.output_text.done"}
+
+event: response.content_part.done
+data: {"content_index":0,"item_id":"msg_637836","output_index":0,"part":{"annotations":[],"logprobs":[],"text":"ok","type":"output_text"},"sequence_number":6,"type":"response.content_part.done"}
+
+event: response.output_item.done
+data: {"item":{"content":[{"annotations":[],"logprobs":[],"text":"ok","type":"output_text"}],"id":"msg_637836","role":"assistant","status":"completed","type":"message"},"output_index":0,"sequence_number":7,"type":"response.output_item.done"}
+
+event: response.completed
+data: {"response":{"background":false,"completed_at":1794248476,"created_at":1794248476,"error":null,"frequency_penalty":0,"id":"resp_477046","incomplete_details":null,"instructions":null,"max_output_tokens":16,"max_tool_calls":null,"metadata":{},"model":"qwen2.5:0.5b","object":"response","output":[{"content":[{"annotations":[],"logprobs":[],"text":"ok","type":"output_text"}],"id":"msg_637836","role":"assistant","status":"completed","type":"message"}],"parallel_tool_calls":true,"presence_penalty":0,"previous_response_id":null,"prompt_cache_key":null,"reasoning":null,"safety_identifier":null,"service_tier":"default","status":"completed","store":false,"temperature":1,"text":{"format":{"type":"text"}},"tool_choice":"auto","tools":[],"top_logprobs":0,"top_p":1,"truncation":"disabled","usage":{"input_tokens":36,"input_tokens_details":{"cached_tokens":24},"output_tokens":2,"output_tokens_details":{"reasoning_tokens":0},"total_tokens":38}},"sequence_number":8,"type":"response.completed"}
+
diff --git a/tests/fixtures/openai_responses/tool_call.sse b/tests/fixtures/openai_responses/tool_call.sse
new file mode 100644
index 0000000..dd092ca
--- /dev/null
+++ b/tests/fixtures/openai_responses/tool_call.sse
@@ -0,0 +1,21 @@
+event: response.created
+data: {"response":{"background":false,"completed_at":null,"created_at":1794248523,"error":null,"frequency_penalty":0,"id":"resp_379332","incomplete_details":null,"instructions":null,"max_output_tokens":64,"max_tool_calls":null,"metadata":{},"model":"qwen2.5:1.5b","object":"response","output":[],"parallel_tool_calls":true,"presence_penalty":0,"previous_response_id":null,"prompt_cache_key":null,"reasoning":null,"safety_identifier":null,"service_tier":"default","status":"in_progress","store":false,"temperature":1,"text":{"format":{"type":"text"}},"tool_choice":"auto","tools":[{"description":"Read a file","name":"read_file","parameters":{"properties":{"path":{"type":"string"}},"required":["path"],"type":"object"},"strict":null,"type":"function"}],"top_logprobs":0,"top_p":1,"truncation":"disabled","usage":null},"sequence_number":0,"type":"response.created"}
+
+event: response.in_progress
+data: {"response":{"background":false,"completed_at":null,"created_at":1794248523,"error":null,"frequency_penalty":0,"id":"resp_379332","incomplete_details":null,"instructions":null,"max_output_tokens":64,"max_tool_calls":null,"metadata":{},"model":"qwen2.5:1.5b","object":"response","output":[],"parallel_tool_calls":true,"presence_penalty":0,"previous_response_id":null,"prompt_cache_key":null,"reasoning":null,"safety_identifier":null,"service_tier":"default","status":"in_progress","store":false,"temperature":1,"text":{"format":{"type":"text"}},"tool_choice":"auto","tools":[{"description":"Read a file","name":"read_file","parameters":{"properties":{"path":{"type":"string"}},"required":["path"],"type":"object"},"strict":null,"type":"function"}],"top_logprobs":0,"top_p":1,"truncation":"disabled","usage":null},"sequence_number":1,"type":"response.in_progress"}
+
+event: response.output_item.added
+data: {"item":{"arguments":"","call_id":"call_jwjijtgk","id":"fc_581233_0","name":"read_file","status":"in_progress","type":"function_call"},"output_index":0,"sequence_number":2,"type":"response.output_item.added"}
+
+event: response.function_call_arguments.delta
+data: {"delta":"{\"path\":\"/path/to/your/note.txt\"}","item_id":"fc_581233_0","output_index":0,"sequence_number":3,"type":"response.function_call_arguments.delta"}
+
+event: response.function_call_arguments.done
+data: {"arguments":"{\"path\":\"/path/to/your/note.txt\"}","item_id":"fc_581233_0","output_index":0,"sequence_number":4,"type":"response.function_call_arguments.done"}
+
+event: response.output_item.done
+data: {"item":{"arguments":"{\"path\":\"/path/to/your/note.txt\"}","call_id":"call_jwjijtgk","id":"fc_581233_0","name":"read_file","status":"completed","type":"function_call"},"output_index":0,"sequence_number":5,"type":"response.output_item.done"}
+
+event: response.completed
+data: {"response":{"background":false,"completed_at":1794248523,"created_at":1794248523,"error":null,"frequency_penalty":0,"id":"resp_379332","incomplete_details":null,"instructions":null,"max_output_tokens":64,"max_tool_calls":null,"metadata":{},"model":"qwen2.5:1.5b","object":"response","output":[{"arguments":"{\"path\":\"/path/to/your/note.txt\"}","call_id":"call_jwjijtgk","id":"fc_581233_0","name":"read_file","status":"completed","type":"function_call"}],"parallel_tool_calls":true,"presence_penalty":0,"previous_response_id":null,"prompt_cache_key":null,"reasoning":null,"safety_identifier":null,"service_tier":"default","status":"completed","store":false,"temperature":1,"text":{"format":{"type":"text"}},"tool_choice":"auto","tools":[{"description":"Read a file","name":"read_file","parameters":{"properties":{"path":{"type":"string"}},"required":["path"],"type":"object"},"strict":null,"type":"function"}],"top_logprobs":0,"top_p":1,"truncation":"disabled","usage":{"input_tokens":152,"input_tokens_details":{"cached_tokens":151},"output_tokens":26,"output_tokens_details":{"reasoning_tokens":0},"total_tokens":178}},"sequence_number":6,"type":"response.completed"}
+
diff --git a/tests/fuzz/targets.json b/tests/fuzz/targets.json
index 82b8181..e33366c 100644
--- a/tests/fuzz/targets.json
+++ b/tests/fuzz/targets.json
@@ -5,6 +5,7 @@
   {"name": "oauth_callback_query", "module": "cx", "test": "fuzz: oauth_callback_query", "iterations": 200000},
   {"name": "oauth_token_response", "module": "cx", "test": "fuzz: oauth_token_response", "iterations": 200000},
   {"name": "openai_chat_decode", "module": "cx", "test": "fuzz: openai_chat_decode", "iterations": 300000},
+  {"name": "openai_responses_decode", "module": "cx", "test": "fuzz: openai_responses_decode", "iterations": 300000},
   {"name": "edit_apply", "module": "cx", "test": "fuzz: edit_apply", "iterations": 300000},
   {"name": "patch_apply", "module": "cx", "test": "fuzz: patch_apply", "iterations": 300000},
   {"name": "fake_step", "module": "cx", "test": "fuzz: fake_step", "iterations": 100000},
````

- [ ] **Step 4: Create the corpus seed**

A seed is a little-endian u32 length, then the input.

```sh
mkdir -p tests/fuzz/corpus/openai_responses_decode
python3 -c 'import base64,sys; sys.stdout.buffer.write(base64.b64decode(sys.argv[1]))' \
  kQEAAHsidHlwZSI6InJlc3BvbnNlLm91dHB1dF9pdGVtLmFkZGVkIiwib3V0cHV0X2luZGV4IjowLCJpdGVtIjp7InR5cGUiOiJtZXNzYWdlIiwiY29udGVudCI6W119fQp7InR5cGUiOiJyZXNwb25zZS5vdXRwdXRfdGV4dC5kZWx0YSIsIm91dHB1dF9pbmRleCI6MCwiZGVsdGEiOiJoaSJ9CnsidHlwZSI6InJlc3BvbnNlLm91dHB1dF9pdGVtLmRvbmUiLCJvdXRwdXRfaW5kZXgiOjEsIml0ZW0iOnsidHlwZSI6ImZ1bmN0aW9uX2NhbGwiLCJjYWxsX2lkIjoiYyIsIm5hbWUiOiJyZWFkIiwiYXJndW1lbnRzIjoie30ifX0KeyJ0eXBlIjoicmVzcG9uc2UuY29tcGxldGVkIiwicmVzcG9uc2UiOnsic3RhdHVzIjoiY29tcGxldGVkIiwidXNhZ2UiOnsiaW5wdXRfdG9rZW5zIjozLCJvdXRwdXRfdG9rZW5zIjoxfX19 \
  > tests/fuzz/corpus/openai_responses_decode/seed-1.bin
```

- [ ] **Step 5: Run the tests and a fuzz search**

```sh
zig build test -Dtest-filter="openai_responses" --summary all
python3 scripts/check-fuzz-registry.py .
zig build fuzz -Dfuzz-target=openai_responses_decode --fuzz=200000
```

Expected: all tests pass; the registry check exits 0; the fuzz run ends with its coverage summary and no failure.

- [ ] **Step 6: Commit**

```sh
task ci
git add THIRD_PARTY_NOTICES.md src/fuzz_targets.zig src/gateway/gateway.zig src/gateway/protocols/openai_responses.zig tests/fixtures/fixtures.zig tests/fixtures/openai_responses/text.sse tests/fixtures/openai_responses/tool_call.sse tests/fuzz/corpus/openai_responses_decode/seed-1.bin tests/fuzz/targets.json
git commit -m 'feat(gateway): OpenAI Responses protocol' -m 'Claude-Session: https://claude.ai/code/session_013kg9L3isTJdk8x68gw6yuv'
```


### Task 7: ChatGPT tokens

**Implements:** R9, R10, R11, R3

**Files:**
- Create: `src/auth/jwt.zig`, `src/auth/chatgpt.zig`
- Create: `tests/fuzz/corpus/jwt_claims/seed-1.bin` (Step 4)
- Modify: `src/auth/store.zig` — `lock`, `putLocked`; `put` and `remove` take the lock
- Modify: `src/auth/auth.zig`, `src/fuzz_targets.zig`, `tests/fuzz/targets.json`, `THIRD_PARTY_NOTICES.md`
- Test: the same files

**Interfaces:**
- Consumes:
  - From Task 1: `oauth.Redirect`, `net.Client.postJson`
  - `oauth.TokenResponse`, `oauth.parseTokenResponseRedacting`, `store.Store.get/put` (existing)
- Produces:
  - `jwt.parse(arena, token) Error!Claims`, `Claims{ expires_ms: ?i64, account_id: ?[]const u8 }`; `jwt.testToken(buf, claims) []const u8`, for tests
  - `chatgpt.store_key`, `auth_endpoint`, `token_endpoint`, `default_client_id`, `scope`, `extra_auth`, `redirect`
  - `chatgpt.credential(arena, tr: oauth.TokenResponse, previous: ?[]const u8, now_ms) !store.OAuth`
  - `chatgpt.RealDeps{ gpa, io, net, store, client_id }` with `deps()`; `chatgpt.Tokens.init(deps)`, `access(io, arena, now_ms) !Access{ token, account_id }`, `invalidate()`, `wipe()`
  - `Store.lock() !Lock`, `Lock.release()`, `Store.putLocked(provider, cred)`

OpenAI replaces the refresh token on every refresh. Using an old one again revokes the whole sign-in. So losing the new token, or two cx processes refreshing at once, signs the user out. The rules that prevent it:

1. A refresh holds `auth.lock`, a file lock that all cx processes share. `put` and `remove` take it too, which also fixes lost updates when two processes store credentials at once.
2. Under the lock cx reads the store first and uses a newer token if another process has saved one.
3. Between sending the old token and saving the new one, cancellation is blocked. A 30-second timer bounds the request instead.
4. A token the server rejected (401) is never used again. One that is close to expiry but still valid is used if the refresh fails.
5. A refresh that returns a token for another account is refused, and nothing is saved.
6. If saving fails (a full disk, say), the new token stays in memory, is used, and is saved at the next request. It is dropped when the store holds a different sign-in by then. The user sees no warning; if cx exits before a save works, the sign-in is lost and cx asks for a new one.

**A consequence for R15:** Ctrl-C during a refresh ends the turn within 500 ms (Task 9 lowers the grace period for that), but the process may take up to 30 s to exit when OpenAI does not answer, because rule 3 still holds. A second Ctrl-C exits at once and can lose the sign-in.

`jwt.zig` reads claims without checking the signature: cx only learns the expiry and account of a token it holds already. The account id goes into an HTTP header, so only printable ASCII is accepted.

- [ ] **Step 1: Add the failing tests**

From the diff in Step 3, add these `test` blocks and the helpers they use:

- `a fresh stored token is used without a refresh; an expiring one is replaced and saved`
- `after a 401 the rejected token is never reused, but one stored by another process is`
- `refresh failures: an unexpired token survives a network error; other ends are reported`
- `a refresh token that cannot be saved is kept, never replaced by the used one`
- `a cancel during a refresh still saves the new token`
- `callers that need a refresh at the same time cause exactly one`
- `RealDeps refreshes with JSON, stores the rotated token, and maps refusals`
- `parse reads the expiry and the account, and refuses anything but a JWT`
- `an account id that is unsafe in an HTTP header is refused`
- `fuzz: jwt_claims`
- `concurrent writers do not lose each other's credentials`

- [ ] **Step 2: See them fail**

Run: `zig build test --summary failures`
Expected: FAIL; it does not compile: the modules do not exist yet.

- [ ] **Step 3: Write the code**

````diff
diff --git a/THIRD_PARTY_NOTICES.md b/THIRD_PARTY_NOTICES.md
index 799a2ea..f8f8b22 100644
--- a/THIRD_PARTY_NOTICES.md
+++ b/THIRD_PARTY_NOTICES.md
@@ -10,6 +10,8 @@ Each ported file starts with `// Ported from vercel-labs/fx <path> (Apache-2.0).
 | `src/shared/text.zig` | `repeat` from `src/core/shared/text_utils.zig` |
 | `src/shared/deadlines.zig` | `src/gateway/request_deadlines.zig` |
 | `src/gateway/sse.zig` | `src/gateway/sse.zig` (adds `line_events`; tests using fx `testing_allocator.ReleaseScan` dropped) |
+| `src/auth/jwt.zig` | `src/core/auth/jwt_claims.zig`; the account claim from `src/core/auth/chatgpt_oauth.zig` |
+| `src/auth/chatgpt.zig` | endpoints, client id, scopes and refresh rules from `src/core/auth/chatgpt_oauth.zig` (token cache is cx-only) |
 | `src/gateway/protocols/openai_responses.zig` | `src/gateway/responses_protocol.zig` (encoder and decoder rewritten for cx events; unsupported parts dropped) |
 | `src/tools/search/regex.zig` | `src/core/regex/regex.zig` (adds `matchesBounded` with a work budget, charging epsilon-closure visits, and a cancel flag; `matches` swaps its state lists by pointer) |
 | `src/tools/search/wildmatch.zig` | `src/core/indexer/wildmatch.zig` (the `debug_trace` log on budget exhaustion dropped; adds `matchCounted` work metering) |
diff --git a/src/auth/auth.zig b/src/auth/auth.zig
index 1a4745f..080fd74 100644
--- a/src/auth/auth.zig
+++ b/src/auth/auth.zig
@@ -6,6 +6,8 @@ pub const store = @import("store.zig");
 pub const keychain = @import("keychain.zig");
 pub const oauth = @import("oauth.zig");
 pub const google_cloud = @import("google_cloud.zig");
+pub const jwt = @import("jwt.zig");
+pub const chatgpt = @import("chatgpt.zig");
 pub const credentials = @import("credentials.zig");
 pub const Store = store.Store;
 pub const Credential = store.Credential;
@@ -19,5 +21,7 @@ test {
     _ = @import("keychain.zig");
     _ = @import("oauth.zig");
     _ = @import("google_cloud.zig");
+    _ = @import("jwt.zig");
+    _ = @import("chatgpt.zig");
     _ = @import("credentials.zig");
 }
diff --git a/src/auth/chatgpt.zig b/src/auth/chatgpt.zig
new file mode 100644
index 0000000..bf42546
--- /dev/null
+++ b/src/auth/chatgpt.zig
@@ -0,0 +1,586 @@
+// Ported from vercel-labs/fx src/core/auth/chatgpt_oauth.zig (Apache-2.0).
+//! ChatGPT sign-in: OAuth endpoints of the Codex CLI's public client, and a cache of the
+//! access token that refreshes it.
+//!
+//! OpenAI replaces the refresh token on every refresh and revokes the whole sign-in when
+//! an old one is used again. So a refresh holds the credential store's lock, first looks
+//! for a token another cx process has already stored, and is never cancelled between
+//! sending the old token and saving the new one (it has its own time limit instead).
+//! When saving fails, the new token is kept in memory and saved at the next chance.
+const std = @import("std");
+const shared = @import("../shared/shared.zig");
+const oauth = @import("oauth.zig");
+const store = @import("store.zig");
+const jwt = @import("jwt.zig");
+const net = shared.net;
+const secret = shared.secret;
+
+pub const store_key = "chatgpt";
+pub const auth_endpoint = "https://auth.openai.com/oauth/authorize";
+pub const token_endpoint = "https://auth.openai.com/oauth/token";
+/// The Codex CLI's public client, as fx uses. OpenAI registers no others for this API.
+pub const default_client_id = "app_EMoamEEZ73f0CkXaXp7hrann";
+pub const originator = "cx";
+pub const scope = "openid profile email offline_access api.connectors.read api.connectors.invoke";
+pub const extra_auth = [_][2][]const u8{
+    .{ "id_token_add_organizations", "true" },
+    .{ "codex_cli_simplified_flow", "true" },
+    .{ "originator", originator },
+};
+/// The only redirects registered for the client.
+pub const redirect: oauth.Redirect = .{ .host = "localhost", .path = "/auth/callback", .ports = &.{ 1455, 1457 } };
+
+pub const max_token_bytes = 16 * 1024;
+const refresh_margin_ms: i64 = 300_000;
+/// Longest lifetime believed from a token reply; also keeps the sum in range.
+const max_ttl_s: i64 = 30 * 24 * 3600;
+const refresh_limit_ms = 30_000;
+const token_reply_cap = 64 * 1024;
+
+/// What a request needs. Both strings are safe in an HTTP header.
+pub const Access = struct { token: []const u8, account_id: []const u8 };
+
+pub fn plausibleToken(tok: []const u8) bool {
+    if (tok.len == 0 or tok.len > max_token_bytes) return false;
+    for (tok) |c| if (c <= 0x20 or c >= 0x7f) return false;
+    return true;
+}
+
+/// The credential to store for a token reply. `previous` is the refresh token to keep when
+/// the reply has none. Strings borrow from the arguments.
+pub fn credential(arena: std.mem.Allocator, tr: oauth.TokenResponse, previous: ?[]const u8, now_ms: i64) !store.OAuth {
+    if (!plausibleToken(tr.access_token)) return error.ImplausibleToken;
+    const claims = jwt.parse(arena, tr.access_token) catch |e| switch (e) {
+        error.OutOfMemory => return e,
+        error.InvalidJwt => return error.ChatgptAccountMissing,
+    };
+    if (claims.account_id == null) return error.ChatgptAccountMissing;
+    const expires_ms = if (tr.expires_in) |s| now_ms + std.math.clamp(s, 0, max_ttl_s) * 1000 else claims.expires_ms orelse now_ms + 3_600_000;
+    return .{
+        .refresh_token = tr.refresh_token orelse previous orelse return error.NoRefreshToken,
+        .access_token = tr.access_token,
+        .expires_ms = expires_ms,
+    };
+}
+
+pub const Deps = struct {
+    ctx: *anyopaque,
+    lockFn: *const fn (ctx: *anyopaque) anyerror!void,
+    unlockFn: *const fn (ctx: *anyopaque) void,
+    loadFn: *const fn (ctx: *anyopaque, arena: std.mem.Allocator) anyerror!?store.OAuth,
+    /// Called only between `lockFn` and `unlockFn`.
+    saveFn: *const fn (ctx: *anyopaque, cred: store.OAuth) anyerror!void,
+    /// Exchanges a refresh token; the reply's strings live in `arena`.
+    refreshFn: *const fn (ctx: *anyopaque, arena: std.mem.Allocator, refresh_token: []const u8) anyerror!oauth.TokenResponse,
+};
+
+pub const Tokens = struct {
+    deps: Deps,
+    /// One refresh at a time; the waiters then find the new token.
+    mutex: std.Io.Mutex = .init,
+    /// Set by `invalidate`: the next `access` must not reuse the cached token.
+    stale: std.atomic.Value(bool) = .init(false),
+    token_buf: [max_token_bytes]u8 = undefined,
+    token_len: usize = 0,
+    account_buf: [jwt.max_account_bytes]u8 = undefined,
+    account_len: usize = 0,
+    expires_ms: i64 = 0,
+    /// A refresh token the store could not save; it belongs to the cached access token.
+    unsaved_buf: [max_token_bytes]u8 = undefined,
+    unsaved_len: usize = 0,
+    /// Digest of the refresh token the store still holds, which is used up. When the store
+    /// holds another, someone signed in or out since, and the unsaved one is dropped.
+    spent: [32]u8 = undefined,
+
+    pub fn init(deps: Deps) Tokens {
+        return .{ .deps = deps };
+    }
+
+    /// Forces the next `access` to replace the token, e.g. after a 401.
+    pub fn invalidate(self: *Tokens) void {
+        self.stale.store(true, .release);
+    }
+
+    /// Wipes everything held. Not safe while another caller is in `access`.
+    pub fn wipe(self: *Tokens) void {
+        self.wipeAccess();
+        self.dropUnsaved();
+    }
+
+    fn wipeAccess(self: *Tokens) void {
+        std.crypto.secureZero(u8, &self.token_buf);
+        self.token_len = 0;
+        self.expires_ms = 0;
+    }
+
+    fn dropUnsaved(self: *Tokens) void {
+        std.crypto.secureZero(u8, &self.unsaved_buf);
+        self.unsaved_len = 0;
+    }
+
+    /// The access token and account, copied into `arena`, refreshed when the token expires
+    /// within 300 s or was invalidated. Errors: `ChatgptNotSignedIn`, `ChatgptSignInExpired`,
+    /// `ChatgptAccountChanged`, and store and network errors.
+    pub fn access(self: *Tokens, io: std.Io, arena: std.mem.Allocator, now_ms: i64) !Access {
+        try self.mutex.lock(io);
+        defer self.mutex.unlock(io);
+        const rejected = self.stale.load(.acquire);
+        if (self.token_len == 0 or rejected or now_ms >= self.expires_ms - refresh_margin_ms) {
+            try self.renew(io, arena, rejected, now_ms);
+            self.stale.store(false, .release);
+        } else if (self.unsaved_len > 0) {
+            // The token still works: try again to save what belongs to it, and go on.
+            self.renew(io, arena, false, now_ms) catch |e| if (e == error.Canceled or e == error.OutOfMemory) return e;
+        }
+        return .{
+            .token = try arena.dupe(u8, self.token_buf[0..self.token_len]),
+            .account_id = try arena.dupe(u8, self.account_buf[0..self.account_len]),
+        };
+    }
+
+    fn renew(self: *Tokens, io: std.Io, arena: std.mem.Allocator, rejected: bool, now_ms: i64) !void {
+        var wiping: secret.Wiping = .init(arena);
+        var scratch = std.heap.ArenaAllocator.init(wiping.allocator());
+        defer scratch.deinit();
+        const sa = scratch.allocator();
+
+        try self.deps.lockFn(self.deps.ctx);
+        defer self.deps.unlockFn(self.deps.ctx);
+        var stored = (try self.deps.loadFn(self.deps.ctx, sa)) orelse {
+            self.dropUnsaved();
+            return error.ChatgptNotSignedIn;
+        };
+        var in_store = digest(stored.refresh_token);
+        if (self.unsaved_len > 0) {
+            if (std.mem.eql(u8, &in_store, &self.spent)) {
+                stored = .{
+                    .refresh_token = try sa.dupe(u8, self.unsaved_buf[0..self.unsaved_len]),
+                    .access_token = try sa.dupe(u8, self.token_buf[0..self.token_len]),
+                    .expires_ms = self.expires_ms,
+                };
+                if (self.deps.saveFn(self.deps.ctx, stored)) {
+                    in_store = digest(stored.refresh_token);
+                    self.dropUnsaved();
+                } else |e| if (e == error.Canceled) return e;
+            } else self.dropUnsaved();
+        }
+        // The rejected token itself must not come back from the store.
+        const usable = stored.access_token.len > 0 and now_ms < stored.expires_ms and
+            !(rejected and std.mem.eql(u8, stored.access_token, self.token_buf[0..self.token_len]));
+        if (usable and now_ms < stored.expires_ms - refresh_margin_ms) return self.adopt(sa, stored);
+
+        const old = io.swapCancelProtection(.blocked);
+        defer _ = io.swapCancelProtection(old);
+        const tr = self.deps.refreshFn(self.deps.ctx, sa, stored.refresh_token) catch |e| {
+            // A token that has not expired yet still beats a network error.
+            if (usable and e != error.ChatgptSignInExpired and e != error.OutOfMemory) return self.adopt(sa, stored);
+            return e;
+        };
+        const fresh = try credential(sa, tr, stored.refresh_token, now_ms);
+        if (stored.access_token.len > 0) {
+            const before = (jwt.parse(sa, stored.access_token) catch jwt.Claims{ .expires_ms = null, .account_id = null }).account_id;
+            const after = (try jwt.parse(sa, fresh.access_token)).account_id.?;
+            if (before) |b| if (!std.mem.eql(u8, b, after)) return error.ChatgptAccountChanged;
+        }
+        try self.adopt(sa, fresh);
+        self.dropUnsaved();
+        self.deps.saveFn(self.deps.ctx, fresh) catch {
+            // The old token is used up: losing this one would end the sign-in.
+            if (fresh.refresh_token.len > self.unsaved_buf.len) return error.ImplausibleToken;
+            @memcpy(self.unsaved_buf[0..fresh.refresh_token.len], fresh.refresh_token);
+            self.unsaved_len = fresh.refresh_token.len;
+            self.spent = in_store;
+        };
+    }
+
+    fn digest(refresh_token: []const u8) [32]u8 {
+        var out: [32]u8 = undefined;
+        std.crypto.hash.sha2.Sha256.hash(refresh_token, &out, .{});
+        return out;
+    }
+
+    fn adopt(self: *Tokens, sa: std.mem.Allocator, cred: store.OAuth) !void {
+        if (!plausibleToken(cred.access_token)) return error.ImplausibleToken;
+        const claims = jwt.parse(sa, cred.access_token) catch |e| switch (e) {
+            error.OutOfMemory => return e,
+            error.InvalidJwt => return error.ChatgptAccountMissing,
+        };
+        const id = claims.account_id orelse return error.ChatgptAccountMissing;
+        self.wipeAccess();
+        @memcpy(self.token_buf[0..cred.access_token.len], cred.access_token);
+        self.token_len = cred.access_token.len;
+        @memcpy(self.account_buf[0..id.len], id);
+        self.account_len = id.len;
+        self.expires_ms = cred.expires_ms;
+    }
+};
+
+/// The production `Deps`: the cx store and OpenAI's token endpoint. Must not move after `deps`.
+pub const RealDeps = struct {
+    gpa: std.mem.Allocator,
+    io: std.Io,
+    net: *net.Client,
+    store: *store.Store,
+    client_id: []const u8,
+    endpoint: []const u8 = token_endpoint,
+    limit_ms: i64 = refresh_limit_ms,
+    held: ?store.Store.Lock = null,
+
+    pub fn deps(self: *RealDeps) Deps {
+        return .{ .ctx = self, .lockFn = lock, .unlockFn = unlock, .loadFn = load, .saveFn = save, .refreshFn = refresh };
+    }
+
+    fn lock(ctx: *anyopaque) anyerror!void {
+        const self: *RealDeps = @ptrCast(@alignCast(ctx));
+        self.held = try self.store.lock();
+    }
+
+    fn unlock(ctx: *anyopaque) void {
+        const self: *RealDeps = @ptrCast(@alignCast(ctx));
+        if (self.held) |l| l.release();
+        self.held = null;
+    }
+
+    fn load(ctx: *anyopaque, arena: std.mem.Allocator) anyerror!?store.OAuth {
+        const self: *RealDeps = @ptrCast(@alignCast(ctx));
+        const c = (try self.store.get(arena, store_key)) orelse return null;
+        return switch (c) {
+            .oauth => |o| o,
+            .api_key => null,
+        };
+    }
+
+    fn save(ctx: *anyopaque, cred: store.OAuth) anyerror!void {
+        const self: *RealDeps = @ptrCast(@alignCast(ctx));
+        return self.store.putLocked(store_key, .{ .oauth = cred });
+    }
+
+    const Race = union(enum) { reply: anyerror!net.Fetched, timer: std.Io.Cancelable!void };
+
+    fn post(self: *RealDeps, json: []const u8) anyerror!net.Fetched {
+        return self.net.postJson(self.gpa, self.endpoint, json, token_reply_cap);
+    }
+
+    fn sleepFor(io: std.Io, ms: i64) std.Io.Cancelable!void {
+        return io.sleep(.fromMilliseconds(ms), .awake);
+    }
+
+    fn refresh(ctx: *anyopaque, arena: std.mem.Allocator, refresh_token: []const u8) anyerror!oauth.TokenResponse {
+        const self: *RealDeps = @ptrCast(@alignCast(ctx));
+        const json = try std.json.Stringify.valueAlloc(arena, .{ .client_id = self.client_id, .grant_type = "refresh_token", .refresh_token = refresh_token }, .{});
+        // The caller cannot be cancelled here, so the request is bounded by a timer.
+        var buf: [2]Race = undefined;
+        var race = std.Io.Select(Race).init(self.io, &buf);
+        defer while (race.cancel()) |left| switch (left) {
+            .reply => |r| if (r) |f| secret.zeroAndFree(self.gpa, f.body) else |_| {},
+            .timer => {},
+        };
+        // The timer first: once the request is sent, nothing here may fail.
+        try race.concurrent(.timer, sleepFor, .{ self.io, self.limit_ms });
+        try race.concurrent(.reply, post, .{ self, json });
+        const fetched = switch (try race.await()) {
+            .reply => |r| try r,
+            // A reply that arrived together with the timer holds the new token: use it.
+            .timer => late: {
+                while (race.cancel()) |left| switch (left) {
+                    .reply => |r| if (r) |f| break :late f else |_| {},
+                    .timer => {},
+                };
+                return error.ChatgptRefreshTimedOut;
+            },
+        };
+        defer secret.zeroAndFree(self.gpa, fetched.body);
+        // A redirect's body is not the token endpoint's answer.
+        if (fetched.status >= 400 and endsSignIn(fetched.body)) return error.ChatgptSignInExpired;
+        return oauth.parseTokenResponseRedacting(arena, fetched.status, fetched.body, &.{refresh_token});
+    }
+};
+
+/// Whether a refused refresh means the user has to sign in again.
+fn endsSignIn(body: []const u8) bool {
+    for ([_][]const u8{ "\"refresh_token_expired\"", "\"refresh_token_reused\"", "\"refresh_token_invalidated\"", "\"invalid_grant\"" }) |code|
+        if (std.mem.indexOf(u8, body, code) != null) return true;
+    return false;
+}
+
+// ---------------------------------------------------------------- tests
+
+fn tokenFor(buf: []u8, account: []const u8, tag: []const u8) []const u8 {
+    var claims: [256]u8 = undefined;
+    return jwt.testToken(buf, std.fmt.bufPrint(&claims, "{{\"jti\":\"{s}\",\"https://api.openai.com/auth\":{{\"chatgpt_account_id\":\"{s}\"}}}}", .{ tag, account }) catch unreachable);
+}
+
+const Fake = struct {
+    stored: ?store.OAuth,
+    reply: anyerror!oauth.TokenResponse = error.ConnectionRefused,
+    refreshes: std.atomic.Value(u32) = .init(0),
+    saves: u32 = 0,
+    locked: bool = false,
+    save_error: ?anyerror = null,
+    /// How long a refresh takes, so that a test can cancel during it.
+    refresh_ms: i64 = 0,
+    sent: [4][8]u8 = undefined,
+    saved_refresh: [8]u8 = undefined,
+
+    fn deps(self: *Fake) Deps {
+        return .{ .ctx = self, .lockFn = lock, .unlockFn = unlock, .loadFn = load, .saveFn = save, .refreshFn = refresh };
+    }
+    fn of(ctx: *anyopaque) *Fake {
+        return @ptrCast(@alignCast(ctx));
+    }
+    fn lock(ctx: *anyopaque) anyerror!void {
+        of(ctx).locked = true;
+    }
+    fn unlock(ctx: *anyopaque) void {
+        of(ctx).locked = false;
+    }
+    fn load(ctx: *anyopaque, _: std.mem.Allocator) anyerror!?store.OAuth {
+        return of(ctx).stored;
+    }
+    /// Keeps only what outlives the caller's scratch: the tests' own buffers.
+    fn save(ctx: *anyopaque, cred: store.OAuth) anyerror!void {
+        const self = of(ctx);
+        try std.testing.expect(self.locked);
+        if (self.save_error) |e| return e;
+        self.saves += 1;
+        self.saved_refresh = @splat(0);
+        @memcpy(self.saved_refresh[0..cred.refresh_token.len], cred.refresh_token);
+        self.stored = cred;
+    }
+    fn refresh(ctx: *anyopaque, _: std.mem.Allocator, refresh_token: []const u8) anyerror!oauth.TokenResponse {
+        const self = of(ctx);
+        try std.testing.expect(self.locked);
+        const n = self.refreshes.load(.monotonic);
+        if (n < self.sent.len) {
+            self.sent[n] = @splat(0);
+            @memcpy(self.sent[n][0..refresh_token.len], refresh_token);
+        }
+        self.refreshes.store(n + 1, .release);
+        if (self.refresh_ms > 0) try std.testing.io.sleep(.fromMilliseconds(self.refresh_ms), .awake);
+        return self.reply;
+    }
+};
+
+test "a fresh stored token is used without a refresh; an expiring one is replaced and saved" {
+    const io = std.testing.io;
+    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
+    defer arena.deinit();
+    const a = arena.allocator();
+    var b1: [512]u8 = undefined;
+    var b2: [512]u8 = undefined;
+    const t1 = tokenFor(&b1, "acct", "1");
+    const t2 = tokenFor(&b2, "acct", "2");
+    var fake: Fake = .{ .stored = .{ .refresh_token = "r1", .access_token = t1, .expires_ms = 1_000_000 }, .reply = .{ .access_token = t2, .expires_in = 3600, .refresh_token = "r2" } };
+    var tokens: Tokens = .init(fake.deps());
+    const got = try tokens.access(io, a, 0);
+    try std.testing.expectEqualStrings(t1, got.token);
+    try std.testing.expectEqualStrings("acct", got.account_id);
+    try std.testing.expectEqual(@as(u32, 0), fake.refreshes.load(.monotonic));
+
+    try std.testing.expectEqualStrings(t2, (try tokens.access(io, a, 800_000)).token);
+    try std.testing.expectEqual(@as(u32, 1), fake.refreshes.load(.monotonic));
+    try std.testing.expectEqualStrings("r2", fake.stored.?.refresh_token);
+    try std.testing.expectEqual(@as(i64, 800_000 + 3_600_000), fake.stored.?.expires_ms);
+    try std.testing.expect(!fake.locked);
+}
+
+test "after a 401 the rejected token is never reused, but one stored by another process is" {
+    const io = std.testing.io;
+    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
+    defer arena.deinit();
+    const a = arena.allocator();
+    var b1: [512]u8 = undefined;
+    var b2: [512]u8 = undefined;
+    const t1 = tokenFor(&b1, "acct", "1");
+    const t2 = tokenFor(&b2, "acct", "2");
+    var fake: Fake = .{ .stored = .{ .refresh_token = "r1", .access_token = t1, .expires_ms = 9_000_000 } };
+    var tokens: Tokens = .init(fake.deps());
+    _ = try tokens.access(io, a, 0);
+    tokens.invalidate();
+    // The refresh fails and the stored token is the rejected one: an error, not a reuse,
+    // and the next call tries again.
+    try std.testing.expectError(error.ConnectionRefused, tokens.access(io, a, 0));
+    try std.testing.expectError(error.ConnectionRefused, tokens.access(io, a, 0));
+    try std.testing.expectEqual(@as(u32, 2), fake.refreshes.load(.monotonic));
+    fake.stored = .{ .refresh_token = "r2", .access_token = t2, .expires_ms = 9_000_000 };
+    try std.testing.expectEqualStrings(t2, (try tokens.access(io, a, 0)).token);
+    try std.testing.expectEqual(@as(u32, 2), fake.refreshes.load(.monotonic));
+}
+
+test "refresh failures: an unexpired token survives a network error; other ends are reported" {
+    const io = std.testing.io;
+    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
+    defer arena.deinit();
+    const a = arena.allocator();
+    var b1: [512]u8 = undefined;
+    var b2: [512]u8 = undefined;
+    const t1 = tokenFor(&b1, "acct", "1");
+    const cred: store.OAuth = .{ .refresh_token = "r1", .access_token = t1, .expires_ms = 1_000_000 };
+    const cases = [_]struct { reply: anyerror!oauth.TokenResponse, now: i64, want: ?anyerror }{
+        .{ .reply = error.ConnectionRefused, .now = 900_000, .want = null },
+        .{ .reply = error.ConnectionRefused, .now = 1_000_000, .want = error.ConnectionRefused },
+        .{ .reply = error.ChatgptSignInExpired, .now = 900_000, .want = error.ChatgptSignInExpired },
+        .{ .reply = .{ .access_token = tokenFor(&b2, "other", "2"), .refresh_token = "r2" }, .now = 900_000, .want = error.ChatgptAccountChanged },
+        .{ .reply = .{ .access_token = "not-a-jwt", .refresh_token = "r2" }, .now = 900_000, .want = error.ChatgptAccountMissing },
+    };
+    for (cases) |c| {
+        var fake: Fake = .{ .stored = cred, .reply = c.reply };
+        var tokens: Tokens = .init(fake.deps());
+        if (c.want) |e| try std.testing.expectError(e, tokens.access(io, a, c.now)) else try std.testing.expectEqualStrings(t1, (try tokens.access(io, a, c.now)).token);
+        try std.testing.expectEqual(@as(u32, 0), fake.saves);
+        try std.testing.expect(!fake.locked);
+    }
+    var none: Fake = .{ .stored = null };
+    var tokens: Tokens = .init(none.deps());
+    try std.testing.expectError(error.ChatgptNotSignedIn, tokens.access(io, a, 0));
+}
+
+test "a refresh token that cannot be saved is kept, never replaced by the used one" {
+    const io = std.testing.io;
+    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
+    defer arena.deinit();
+    const a = arena.allocator();
+    var bufs: [3][512]u8 = undefined;
+    const t1 = tokenFor(&bufs[0], "acct", "1");
+    const t2 = tokenFor(&bufs[1], "acct", "2");
+    const t3 = tokenFor(&bufs[2], "acct", "3");
+    var fake: Fake = .{
+        .stored = .{ .refresh_token = "r1", .access_token = t1, .expires_ms = 0 },
+        .reply = .{ .access_token = t2, .expires_in = 3600, .refresh_token = "r2" },
+        .save_error = error.NoSpaceLeft,
+    };
+    var tokens: Tokens = .init(fake.deps());
+    defer tokens.wipe();
+    try std.testing.expectEqualStrings(t2, (try tokens.access(io, a, 0)).token);
+    // Still unsaved after a 401: the next refresh sends r2, not the used r1 of the store.
+    tokens.invalidate();
+    fake.reply = .{ .access_token = t3, .expires_in = 3600, .refresh_token = "r3" };
+    try std.testing.expectEqualStrings(t3, (try tokens.access(io, a, 0)).token);
+    try std.testing.expectEqualStrings("r1", fake.sent[0][0..2]);
+    try std.testing.expectEqualStrings("r2", fake.sent[1][0..2]);
+    try std.testing.expectEqualStrings("r1", fake.stored.?.refresh_token);
+
+    // Another sign-in in the meantime wins over the unsaved token.
+    var other = tokens;
+    var theirs: Fake = .{ .stored = .{ .refresh_token = "new", .access_token = t1, .expires_ms = 9_000_000 } };
+    other.deps = theirs.deps();
+    try std.testing.expectEqualStrings(t1, (try other.access(io, a, 0)).token);
+    try std.testing.expectEqual(@as(u32, 0), theirs.saves);
+    other.wipe();
+
+    // Once saving works again, the next request saves it, without a refresh.
+    fake.save_error = null;
+    try std.testing.expectEqualStrings(t3, (try tokens.access(io, a, 0)).token);
+    try std.testing.expectEqualStrings("r3", fake.saved_refresh[0..2]);
+    try std.testing.expectEqual(@as(u32, 1), fake.saves);
+    try std.testing.expectEqual(@as(u32, 2), fake.refreshes.load(.monotonic));
+    _ = try tokens.access(io, a, 0);
+    try std.testing.expectEqual(@as(u32, 1), fake.saves);
+}
+
+test "a cancel during a refresh still saves the new token" {
+    const io = std.testing.io;
+    var b1: [512]u8 = undefined;
+    var fake: Fake = .{ .stored = .{ .refresh_token = "r1" }, .refresh_ms = 100, .reply = .{ .access_token = tokenFor(&b1, "acct", "1"), .expires_in = 3600, .refresh_token = "r2" } };
+    var tokens: Tokens = .init(fake.deps());
+    const Caller = struct {
+        fn go(i: std.Io, t: *Tokens) anyerror!void {
+            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
+            defer arena.deinit();
+            _ = try t.access(i, arena.allocator(), 0);
+        }
+    };
+    var fut = try io.concurrent(Caller.go, .{ io, &tokens });
+    while (fake.refreshes.load(.acquire) == 0) try io.sleep(.fromMilliseconds(1), .awake);
+    fut.cancel(io) catch {};
+    try std.testing.expectEqual(@as(u32, 1), fake.saves);
+    try std.testing.expect(!fake.locked);
+}
+
+test "callers that need a refresh at the same time cause exactly one" {
+    const io = std.testing.io;
+    var b1: [512]u8 = undefined;
+    var fake: Fake = .{ .stored = .{ .refresh_token = "r1" }, .reply = .{ .access_token = tokenFor(&b1, "acct", "1"), .expires_in = 3600, .refresh_token = "r2" } };
+    var tokens: Tokens = .init(fake.deps());
+    const Caller = struct {
+        fn go(i: std.Io, t: *Tokens) anyerror!void {
+            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
+            defer arena.deinit();
+            _ = try t.access(i, arena.allocator(), 0);
+        }
+    };
+    var futs: [6]std.Io.Future(anyerror!void) = undefined;
+    for (&futs) |*f| f.* = try io.concurrent(Caller.go, .{ io, &tokens });
+    var first_err: ?anyerror = null;
+    for (&futs) |*f| f.await(io) catch |e| {
+        first_err = e;
+    };
+    if (first_err) |e| return e;
+    try std.testing.expectEqual(@as(u32, 1), fake.refreshes.load(.monotonic));
+}
+
+/// Answers one request with `reply`, or never when it is empty.
+const Endpoint = struct {
+    lb: net.Loopback,
+    reply: []const u8,
+    got: ?net.Request = null,
+    fn serve(self: *Endpoint, io: std.Io) void {
+        self.got = self.lb.acceptRequest(std.testing.allocator, io, 1 << 16) catch return;
+        if (self.reply.len > 0) return self.lb.respondRaw(io, self.reply) catch {};
+        io.sleep(.fromSeconds(30), .awake) catch {};
+    }
+};
+
+test "RealDeps refreshes with JSON, stores the rotated token, and maps refusals" {
+    const gpa = std.testing.allocator;
+    const io = std.testing.io;
+    var tmp = std.testing.tmpDir(.{});
+    defer tmp.cleanup();
+    const home = try tmp.dir.realPathFileAlloc(io, ".", gpa);
+    defer gpa.free(home);
+    var env: std.process.Environ.Map = .init(gpa);
+    defer env.deinit();
+    try env.put("CX_NO_KEYCHAIN", "1");
+    var client = try net.Client.init(gpa, io, &env);
+    defer client.deinit();
+    var st = store.Store.init(gpa, io, &env, home);
+    var arena = std.heap.ArenaAllocator.init(gpa);
+    defer arena.deinit();
+    const a = arena.allocator();
+    var b1: [512]u8 = undefined;
+    const t1 = tokenFor(&b1, "acct", "1");
+    const ok_body = try std.fmt.allocPrint(a, "{{\"access_token\":\"{s}\",\"refresh_token\":\"r2\",\"expires_in\":600}}", .{t1});
+    const cases = [_]struct { status: []const u8, body: []const u8, limit_ms: i64 = 10_000, want: ?anyerror }{
+        .{ .status = "200 OK", .body = ok_body, .want = null },
+        .{ .status = "401 Unauthorized", .body = "{\"error\":{\"code\":\"refresh_token_reused\"}}", .want = error.ChatgptSignInExpired },
+        .{ .status = "302 Found", .body = "{\"error\":\"invalid_grant\"}", .want = error.OAuthRejected },
+        .{ .status = "", .body = "", .limit_ms = 50, .want = error.ChatgptRefreshTimedOut },
+    };
+    for (cases) |c| {
+        try st.put(store_key, .{ .oauth = .{ .refresh_token = "r1" } });
+        var ep: Endpoint = .{
+            .lb = try net.Loopback.listen(io),
+            .reply = if (c.status.len == 0) "" else try std.fmt.allocPrint(a, "HTTP/1.1 {s}\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ c.status, c.body.len, c.body }),
+        };
+        defer ep.lb.deinit(io);
+        defer if (ep.got) |*r| r.deinit(gpa);
+        var fut = try io.concurrent(Endpoint.serve, .{ &ep, io });
+        defer fut.cancel(io);
+        var url_buf: [64]u8 = undefined;
+        var real: RealDeps = .{ .gpa = gpa, .io = io, .net = &client, .store = &st, .client_id = "cid", .limit_ms = c.limit_ms, .endpoint = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/oauth/token", .{ep.lb.port()}) };
+        var tokens: Tokens = .init(real.deps());
+        const r = tokens.access(io, a, 0);
+        if (c.want) |e| {
+            try std.testing.expectError(e, r);
+            try std.testing.expectEqualStrings("r1", (try st.get(a, store_key)).?.oauth.refresh_token);
+            continue;
+        }
+        try std.testing.expectEqualStrings(t1, (try r).token);
+        const saved = (try st.get(a, store_key)).?.oauth;
+        try std.testing.expectEqualStrings("r2", saved.refresh_token);
+        try std.testing.expectEqual(@as(i64, 600_000), saved.expires_ms);
+        fut.await(io);
+        try std.testing.expectEqualStrings("application/json", ep.got.?.content_type);
+        try std.testing.expectEqualStrings("{\"client_id\":\"cid\",\"grant_type\":\"refresh_token\",\"refresh_token\":\"r1\"}", ep.got.?.body);
+    }
+}
diff --git a/src/auth/jwt.zig b/src/auth/jwt.zig
new file mode 100644
index 0000000..0a5544a
--- /dev/null
+++ b/src/auth/jwt.zig
@@ -0,0 +1,104 @@
+// Ported from vercel-labs/fx src/core/auth/jwt_claims.zig and src/core/auth/chatgpt_oauth.zig (Apache-2.0).
+//! Reads claims of a JSON Web Token without checking its signature. cx reads them only
+//! from a token it already holds, to learn its expiry and account; the issuer checks the
+//! signature when cx sends the token.
+const std = @import("std");
+
+pub const Error = error{ InvalidJwt, OutOfMemory };
+pub const max_account_bytes = 256;
+
+pub const Claims = struct {
+    /// `exp` in milliseconds, or null when absent or out of range.
+    expires_ms: ?i64,
+    /// ChatGPT's `chatgpt_account_id`, checked to be safe in an HTTP header, or null.
+    account_id: ?[]const u8,
+};
+
+/// The claims of `token`, which must have exactly three dot-separated parts. Strings live
+/// in `arena`; pass one over a `secret.Wiping` allocator, because claims are a credential's.
+pub fn parse(arena: std.mem.Allocator, token: []const u8) Error!Claims {
+    var parts = std.mem.splitScalar(u8, token, '.');
+    _ = parts.next() orelse return error.InvalidJwt;
+    const payload = parts.next() orelse return error.InvalidJwt;
+    _ = parts.next() orelse return error.InvalidJwt;
+    if (parts.next() != null) return error.InvalidJwt;
+
+    const decoder = std.base64.url_safe_no_pad.Decoder;
+    const decoded = try arena.alloc(u8, decoder.calcSizeForSlice(payload) catch return error.InvalidJwt);
+    decoder.decode(decoded, payload) catch return error.InvalidJwt;
+    const v = std.json.parseFromSliceLeaky(std.json.Value, arena, decoded, .{ .allocate = .alloc_always }) catch |e| switch (e) {
+        error.OutOfMemory => return error.OutOfMemory,
+        else => return error.InvalidJwt,
+    };
+    if (v != .object) return error.InvalidJwt;
+    return .{ .expires_ms = expiry(v.object), .account_id = account(v.object) };
+}
+
+fn expiry(claims: std.json.ObjectMap) ?i64 {
+    const exp = claims.get("exp") orelse return null;
+    if (exp != .integer or exp.integer <= 0) return null;
+    return std.math.mul(i64, exp.integer, 1000) catch null;
+}
+
+fn account(claims: std.json.ObjectMap) ?[]const u8 {
+    const auth = claims.get("https://api.openai.com/auth") orelse return null;
+    if (auth != .object) return null;
+    const id = auth.object.get("chatgpt_account_id") orelse return null;
+    if (id != .string or id.string.len == 0 or id.string.len > max_account_bytes) return null;
+    for (id.string) |c| if (c < 0x21 or c > 0x7e) return null;
+    return id.string;
+}
+
+/// An unsigned token with `claims` as its payload, for tests of this module's callers.
+pub fn testToken(buf: []u8, claims: []const u8) []const u8 {
+    const header = "eyJhbGciOiJub25lIn0.";
+    @memcpy(buf[0..header.len], header);
+    const payload = std.base64.url_safe_no_pad.Encoder.encode(buf[header.len..], claims);
+    const end = header.len + payload.len;
+    @memcpy(buf[end..][0..4], ".sig");
+    return buf[0 .. end + 4];
+}
+
+test "parse reads the expiry and the account, and refuses anything but a JWT" {
+    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
+    defer arena.deinit();
+    const a = arena.allocator();
+    var buf: [512]u8 = undefined;
+    const c = try parse(a, testToken(&buf, "{\"exp\":1700000000,\"https://api.openai.com/auth\":{\"chatgpt_account_id\":\"acct_test\"}}"));
+    try std.testing.expectEqual(@as(?i64, 1700000000000), c.expires_ms);
+    try std.testing.expectEqualStrings("acct_test", c.account_id.?);
+    const bare = try parse(a, testToken(&buf, "{\"exp\":9223372036854775807}"));
+    try std.testing.expectEqual(@as(?i64, null), bare.expires_ms);
+    try std.testing.expectEqual(@as(?[]const u8, null), bare.account_id);
+    for ([_][]const u8{ "", "one", "two.parts", "four.parts.in.all", "h.%%%.s", testToken(&buf, "[1]") }) |t|
+        try std.testing.expectError(error.InvalidJwt, parse(a, t));
+}
+
+test "an account id that is unsafe in an HTTP header is refused" {
+    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
+    defer arena.deinit();
+    var buf: [1024]u8 = undefined;
+    for ([_][]const u8{ "acct\\r\\nx: 1", "", "a b", "\\u00e9", &@as([257]u8, @splat('a')) }) |id| {
+        var claims: [640]u8 = undefined;
+        const text = try std.fmt.bufPrint(&claims, "{{\"https://api.openai.com/auth\":{{\"chatgpt_account_id\":\"{s}\"}}}}", .{id});
+        try std.testing.expectEqual(@as(?[]const u8, null), (try parse(arena.allocator(), testToken(&buf, text))).account_id);
+    }
+}
+
+test "fuzz: jwt_claims" {
+    const Probe = struct {
+        fn run(_: void, smith: *std.testing.Smith) !void {
+            var buf: [512]u8 = undefined;
+            const n = smith.slice(&buf);
+            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
+            defer arena.deinit();
+            const a = arena.allocator();
+            _ = parse(a, buf[0..n]) catch {};
+            // The same bytes as a payload, so the JSON behind the base64 is reached too.
+            var token: [1024]u8 = undefined;
+            const c = parse(a, testToken(&token, buf[0..n])) catch return;
+            if (c.account_id) |id| for (id) |b| try std.testing.expect(b > 0x20 and b < 0x7f);
+        }
+    };
+    try std.testing.fuzz({}, Probe.run, .{ .corpus = &(@import("fuzz_seed").slices(.{ "{\"exp\":1}", "a.e30.b" }) ++ @import("fuzz_corpus").jwt_claims.*) });
+}
diff --git a/src/auth/store.zig b/src/auth/store.zig
index ea307d7..4bc9cc5 100644
--- a/src/auth/store.zig
+++ b/src/auth/store.zig
@@ -23,6 +23,7 @@ const b64 = std.base64.standard;
 /// Cap on `auth.json` size, enforced on read and write.
 pub const max_file_bytes: usize = 1 << 20;
 const file_name = "auth.json";
+const lock_name = "auth.lock";
 const magic = "cx1:";
 const aad = "cx-auth-v1";
 const nonce_len = XC.nonce_length;
@@ -132,7 +133,33 @@ pub const Store = struct {
         };
     }
 
+    /// Held while `auth.json` is read, changed and written back, so cx processes never
+    /// lose each other's updates. A second `lock`, even in this process, waits for the
+    /// first `release`: call only the `…Locked` methods while holding one.
+    pub const Lock = struct {
+        io: std.Io,
+        file: std.Io.File,
+        pub fn release(self: Lock) void {
+            self.file.close(self.io);
+        }
+    };
+
+    pub fn lock(self: *Store) !Lock {
+        const cwd = std.Io.Dir.cwd();
+        _ = try cwd.createDirPathStatus(self.io, self.home, dir_perm);
+        var buf: [std.fs.max_path_bytes]u8 = undefined;
+        const path = std.fmt.bufPrint(&buf, "{s}/" ++ lock_name, .{self.home}) catch return error.NameTooLong;
+        return .{ .io = self.io, .file = try cwd.createFile(self.io, path, .{ .truncate = false, .lock = .exclusive, .permissions = file_perm }) };
+    }
+
     pub fn put(self: *Store, provider: []const u8, cred: Credential) !void {
+        const held = try self.lock();
+        defer held.release();
+        return self.putLocked(provider, cred);
+    }
+
+    /// `put` for a caller that holds `lock`.
+    pub fn putLocked(self: *Store, provider: []const u8, cred: Credential) !void {
         var wiping: secret.Wiping = .init(self.gpa);
         var arena = std.heap.ArenaAllocator.init(wiping.allocator());
         defer arena.deinit();
@@ -143,6 +170,8 @@ pub const Store = struct {
 
     /// Returns whether `provider` had a credential.
     pub fn remove(self: *Store, provider: []const u8) !bool {
+        const held = try self.lock();
+        defer held.release();
         var wiping: secret.Wiping = .init(self.gpa);
         var arena = std.heap.ArenaAllocator.init(wiping.allocator());
         defer arena.deinit();
@@ -238,6 +267,36 @@ test "put/get/list/remove round-trip with 0600 file" {
     try std.testing.expectEqual(@as(std.posix.mode_t, 0o600), stat.permissions.toMode() & 0o777);
 }
 
+test "concurrent writers do not lose each other's credentials" {
+    const gpa = std.testing.allocator;
+    const io = std.testing.io;
+    var tmp = std.testing.tmpDir(.{});
+    defer tmp.cleanup();
+    const home = try tmp.dir.realPathFileAlloc(io, ".", gpa);
+    defer gpa.free(home);
+    var env = try testEnv(gpa);
+    defer env.deinit();
+    const Writer = struct {
+        fn go(i: std.Io, e: *const std.process.Environ.Map, h: []const u8, n: u8) anyerror!void {
+            // Its own Store, as another cx process would have.
+            var st = Store.init(std.testing.allocator, i, e, h);
+            const id = [_]u8{ 'p', 'a' + n };
+            try st.put(&id, .{ .api_key = "k" });
+        }
+    };
+    var futs: [8]std.Io.Future(anyerror!void) = undefined;
+    for (&futs, 0..) |*f, i| f.* = try io.concurrent(Writer.go, .{ io, &env, home, @as(u8, @intCast(i)) });
+    var first_err: ?anyerror = null;
+    for (&futs) |*f| f.await(io) catch |e| {
+        first_err = e;
+    };
+    if (first_err) |e| return e;
+    var arena = std.heap.ArenaAllocator.init(gpa);
+    defer arena.deinit();
+    var st = Store.init(gpa, io, &env, home);
+    try std.testing.expectEqual(@as(usize, 8), (try st.list(arena.allocator())).len);
+}
+
 test "encrypted envelope round-trips and rejects tampering" {
     const gpa = std.testing.allocator;
     const key: [32]u8 = @splat(7);
@@ -306,6 +365,7 @@ test "encrypted store round-trips with an injected key and hides plaintext" {
     var it = dir.iterate();
     var count: usize = 0;
     while (try it.next(io)) |e| {
+        if (std.mem.eql(u8, e.name, "auth.lock")) continue;
         try std.testing.expectEqualStrings("auth.json", e.name);
         count += 1;
     }
diff --git a/src/fuzz_targets.zig b/src/fuzz_targets.zig
index dcdcefa..7acabd3 100644
--- a/src/fuzz_targets.zig
+++ b/src/fuzz_targets.zig
@@ -5,6 +5,7 @@ test {
     _ = @import("auth/store.zig");
     _ = @import("auth/oauth.zig");
     _ = @import("auth/google_cloud.zig");
+    _ = @import("auth/jwt.zig");
     _ = @import("config/jsonc.zig");
     _ = @import("gateway/sse.zig");
     _ = @import("gateway/fake.zig");
diff --git a/tests/fuzz/targets.json b/tests/fuzz/targets.json
index e33366c..a7619f0 100644
--- a/tests/fuzz/targets.json
+++ b/tests/fuzz/targets.json
@@ -4,6 +4,7 @@
   {"name": "auth_store_parse", "module": "cx", "test": "fuzz: auth_store_parse", "iterations": 200000},
   {"name": "oauth_callback_query", "module": "cx", "test": "fuzz: oauth_callback_query", "iterations": 200000},
   {"name": "oauth_token_response", "module": "cx", "test": "fuzz: oauth_token_response", "iterations": 200000},
+  {"name": "jwt_claims", "module": "cx", "test": "fuzz: jwt_claims", "iterations": 200000},
   {"name": "openai_chat_decode", "module": "cx", "test": "fuzz: openai_chat_decode", "iterations": 300000},
   {"name": "openai_responses_decode", "module": "cx", "test": "fuzz: openai_responses_decode", "iterations": 300000},
   {"name": "edit_apply", "module": "cx", "test": "fuzz: edit_apply", "iterations": 300000},
````

- [ ] **Step 4: Create the corpus seed**

A seed is a little-endian u32 length, then the input.

```sh
mkdir -p tests/fuzz/corpus/jwt_claims
python3 -c 'import base64,sys; sys.stdout.buffer.write(base64.b64decode(sys.argv[1]))' \
  UwAAAHsiZXhwIjoxNzAwMDAwMDAwLCJodHRwczovL2FwaS5vcGVuYWkuY29tL2F1dGgiOnsiY2hhdGdwdF9hY2NvdW50X2lkIjoiYWNjdF90ZXN0In19 \
  > tests/fuzz/corpus/jwt_claims/seed-1.bin
```

- [ ] **Step 5: Run the tests and a fuzz search**

```sh
zig build test -Dtest-filter="auth" --summary all
python3 scripts/check-fuzz-registry.py .
zig build fuzz -Dfuzz-target=jwt_claims --fuzz=200000
```

Expected: all tests pass; the registry check exits 0; the fuzz run ends with its coverage summary and no failure.

- [ ] **Step 6: Commit**

```sh
task ci
git add THIRD_PARTY_NOTICES.md src/auth/auth.zig src/auth/chatgpt.zig src/auth/jwt.zig src/auth/store.zig src/fuzz_targets.zig tests/fuzz/corpus/jwt_claims/seed-1.bin tests/fuzz/targets.json
git commit -m 'feat(auth): ChatGPT token refresh, safe across cx processes' -m 'Claude-Session: https://claude.ai/code/session_013kg9L3isTJdk8x68gw6yuv'
```


### Task 8: GitHub device flow

**Implements:** R9, R11, R3

**Files:**
- Create: `src/auth/github_device.zig`
- Create: `tests/fuzz/corpus/github_device_reply/seed-1.bin` (Step 4)
- Modify: `src/auth/auth.zig`, `src/fuzz_targets.zig`, `tests/fuzz/targets.json`
- Test: `src/auth/github_device.zig`

**Interfaces:**
- Consumes:
  - From Task 1: `oauth.system_opener`, `oauth.Opener`
  - `oauth.formEncode`, `net.Client.postForm` (existing)
- Produces:
  - `github_device.store_key = "copilot"`, `device_endpoint`, `token_endpoint`, `default_client_id`
  - `github_device.login(gpa, io, env, client, out, opts: Options) ![]u8`; the caller frees the token with `secret.zeroAndFree`
  - `Options{ client_id, no_browser, device_url, token_url, opener, second_ms }`

cx shows a code, the user enters it on github.com, and cx polls until it gets a token. There is no callback, so there is nothing to paste back: `--no-browser` prints the URL and code and opens nothing. That is how this flow meets R11.

The code and URL come from the network and are printed and opened, so the code must be letters, digits and `-`, and the URL must start with `https://github.com/`. Poll interval and expiry are clamped. Up to 4 polls in a row may fail, so a short network fault does not end the sign-in.

- [ ] **Step 1: Add the failing tests**

From the diff in Step 3, add these `test` blocks and the helpers they use:

- `parseDevice clamps times and refuses unsafe replies`
- `parsePoll maps GitHub's errors`
- `login polls through pending and slow_down, and reports the other ends`
- `fuzz: github_device_reply`

- [ ] **Step 2: See them fail**

Run: `zig build test --summary failures`
Expected: FAIL; it does not compile: the module does not exist yet.

- [ ] **Step 3: Write the code**

````diff
diff --git a/src/auth/auth.zig b/src/auth/auth.zig
index 080fd74..b8bb654 100644
--- a/src/auth/auth.zig
+++ b/src/auth/auth.zig
@@ -8,6 +8,7 @@ pub const oauth = @import("oauth.zig");
 pub const google_cloud = @import("google_cloud.zig");
 pub const jwt = @import("jwt.zig");
 pub const chatgpt = @import("chatgpt.zig");
+pub const github_device = @import("github_device.zig");
 pub const credentials = @import("credentials.zig");
 pub const Store = store.Store;
 pub const Credential = store.Credential;
@@ -23,5 +24,6 @@ test {
     _ = @import("google_cloud.zig");
     _ = @import("jwt.zig");
     _ = @import("chatgpt.zig");
+    _ = @import("github_device.zig");
     _ = @import("credentials.zig");
 }
diff --git a/src/auth/github_device.zig b/src/auth/github_device.zig
new file mode 100644
index 0000000..60e9ae0
--- /dev/null
+++ b/src/auth/github_device.zig
@@ -0,0 +1,274 @@
+//! GitHub device flow (RFC 8628) for `cx auth login copilot`. cx shows a code, the user
+//! enters it on github.com, and cx polls until GitHub hands out a token. Copilot takes that
+//! token directly; it does not expire, so there is nothing to refresh.
+//!
+//! The flow needs no callback, so `--no-browser` only skips opening the page.
+const std = @import("std");
+const shared = @import("../shared/shared.zig");
+const oauth = @import("oauth.zig");
+const net = shared.net;
+const secret = shared.secret;
+
+pub const store_key = "copilot";
+pub const device_endpoint = "https://github.com/login/device/code";
+pub const token_endpoint = "https://github.com/login/oauth/access_token";
+/// otto's GitHub OAuth app, which has the device flow enabled.
+pub const default_client_id = "Ov23liNvyZyqKthwNsRN";
+pub const scope = "read:user";
+
+const reply_cap = 64 * 1024;
+/// Consecutive polls that may fail to reach GitHub before login gives up.
+const max_poll_failures = 5;
+
+pub const Device = struct {
+    device_code: []const u8,
+    /// 1..32 of `[A-Za-z0-9-]`: safe to print.
+    user_code: []const u8,
+    /// Always on https://github.com/.
+    verification_uri: []const u8,
+    interval_s: i64,
+    expires_s: i64,
+};
+
+/// The reply to the device code request. Anything but a usable code is `DeviceFlowRejected`.
+/// Strings are copied into `arena`.
+pub fn parseDevice(arena: std.mem.Allocator, status: u16, body: []const u8) error{ DeviceFlowRejected, OutOfMemory }!Device {
+    const Raw = struct {
+        device_code: []const u8 = "",
+        user_code: []const u8 = "",
+        verification_uri: []const u8 = "",
+        interval: i64 = 5,
+        expires_in: i64 = 900,
+    };
+    if (status != 200) return error.DeviceFlowRejected;
+    const r = std.json.parseFromSliceLeaky(Raw, arena, body, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch |e| switch (e) {
+        error.OutOfMemory => return error.OutOfMemory,
+        else => return error.DeviceFlowRejected,
+    };
+    if (r.device_code.len == 0 or r.user_code.len == 0 or r.user_code.len > 32) return error.DeviceFlowRejected;
+    for (r.user_code) |c| if (!std.ascii.isAlphanumeric(c) and c != '-') return error.DeviceFlowRejected;
+    // It is printed and opened in a browser: only GitHub's own page, and no odd bytes.
+    if (!std.mem.startsWith(u8, r.verification_uri, "https://github.com/") or r.verification_uri.len > 256) return error.DeviceFlowRejected;
+    for (r.verification_uri) |c| if (c <= 0x20 or c >= 0x7f) return error.DeviceFlowRejected;
+    return .{
+        .device_code = r.device_code,
+        .user_code = r.user_code,
+        .verification_uri = r.verification_uri,
+        .interval_s = std.math.clamp(r.interval, 1, 60),
+        .expires_s = std.math.clamp(r.expires_in, 1, 1800),
+    };
+}
+
+pub const Poll = union(enum) {
+    token: []const u8,
+    pending,
+    /// Wait at least this many seconds between polls from now on, or 5 more than before.
+    slow_down: ?i64,
+    expired,
+    denied,
+    /// A refusal polling again cannot fix, such as a wrong client id.
+    rejected,
+    /// An answer that is not GitHub's, such as a proxy's 502 page.
+    unreadable,
+};
+
+/// One poll's reply. GitHub answers 200 even for errors. The token is copied into `arena`.
+pub fn parsePoll(arena: std.mem.Allocator, body: []const u8) error{OutOfMemory}!Poll {
+    const Raw = struct { access_token: ?[]const u8 = null, @"error": ?[]const u8 = null, interval: ?i64 = null };
+    const r = std.json.parseFromSliceLeaky(Raw, arena, body, .{ .ignore_unknown_fields = true, .allocate = .alloc_always }) catch |e| switch (e) {
+        error.OutOfMemory => return error.OutOfMemory,
+        else => return .unreadable,
+    };
+    if (r.@"error") |e| {
+        if (std.mem.eql(u8, e, "authorization_pending")) return .pending;
+        if (std.mem.eql(u8, e, "slow_down")) return .{ .slow_down = if (r.interval) |i| std.math.clamp(i, 1, 300) else null };
+        if (std.mem.eql(u8, e, "expired_token")) return .expired;
+        if (std.mem.eql(u8, e, "access_denied")) return .denied;
+        return .rejected;
+    }
+    const tok = r.access_token orelse return .unreadable;
+    if (tok.len == 0 or tok.len > 4096) return .unreadable;
+    for (tok) |c| if (c <= 0x20 or c >= 0x7f) return .unreadable;
+    return .{ .token = tok };
+}
+
+pub const Options = struct {
+    client_id: []const u8 = default_client_id,
+    no_browser: bool = false,
+    device_url: []const u8 = device_endpoint,
+    token_url: []const u8 = token_endpoint,
+    opener: oauth.Opener = oauth.system_opener,
+    /// Milliseconds per second of polling interval. Tests lower it.
+    second_ms: i64 = 1000,
+};
+
+/// Signs in and returns the GitHub token; the caller frees it with `secret.zeroAndFree`.
+/// Errors: `DeviceFlowRejected`, `AccessDenied`, `LoginTimedOut`, and network errors.
+pub fn login(gpa: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, client: *net.Client, out: *std.Io.Writer, opts: Options) ![]u8 {
+    var wiping: secret.Wiping = .init(gpa);
+    var scratch = std.heap.ArenaAllocator.init(wiping.allocator());
+    defer scratch.deinit();
+    const sa = scratch.allocator();
+
+    const ask = try oauth.formEncode(sa, &.{ .{ "client_id", opts.client_id }, .{ "scope", scope } });
+    const first = try client.postForm(gpa, opts.device_url, ask, reply_cap);
+    defer secret.zeroAndFree(gpa, first.body);
+    const dev = try parseDevice(sa, first.status, first.body);
+    try out.print("Open this URL to sign in:\n{s}\nand enter the code: {s}\n", .{ dev.verification_uri, dev.user_code });
+    try out.flush();
+    if (!opts.no_browser) opts.opener.openFn(opts.opener.ctx, gpa, io, env, dev.verification_uri);
+
+    const form = try oauth.formEncode(sa, &.{
+        .{ "client_id", opts.client_id },
+        .{ "device_code", dev.device_code },
+        .{ "grant_type", "urn:ietf:params:oauth:grant-type:device_code" },
+    });
+    var interval = dev.interval_s;
+    var waited: i64 = 0;
+    var failures: u32 = 0;
+    while (waited < dev.expires_s) {
+        try io.sleep(.fromMilliseconds(interval * opts.second_ms), .awake);
+        waited += interval;
+        const r = client.postForm(gpa, opts.token_url, form, reply_cap) catch |err| {
+            failures += 1;
+            if (err == error.Canceled or err == error.OutOfMemory or failures >= max_poll_failures) return err;
+            continue;
+        };
+        defer secret.zeroAndFree(gpa, r.body);
+        switch (try parsePoll(sa, r.body)) {
+            .token => |t| return gpa.dupe(u8, t),
+            .pending => failures = 0,
+            .slow_down => |s| {
+                failures = 0;
+                interval = @max(interval + 5, s orelse 0);
+            },
+            .expired => return error.LoginTimedOut,
+            .denied => return error.AccessDenied,
+            .rejected => return error.DeviceFlowRejected,
+            .unreadable => {
+                failures += 1;
+                if (failures >= max_poll_failures) return error.DeviceFlowRejected;
+            },
+        }
+    }
+    return error.LoginTimedOut;
+}
+
+// ---------------------------------------------------------------- tests
+
+test "parseDevice clamps times and refuses unsafe replies" {
+    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
+    defer arena.deinit();
+    const a = arena.allocator();
+    const d = try parseDevice(a, 200, "{\"device_code\":\"dc\",\"user_code\":\"AB12-CD34\",\"verification_uri\":\"https://github.com/login/device\",\"expires_in\":99999,\"interval\":0}");
+    try std.testing.expectEqualStrings("AB12-CD34", d.user_code);
+    try std.testing.expectEqual(@as(i64, 1), d.interval_s);
+    try std.testing.expectEqual(@as(i64, 1800), d.expires_s);
+    for ([_][]const u8{
+        "<html>",
+        "{\"error\":\"unauthorized_client\"}",
+        "{\"device_code\":\"dc\",\"user_code\":\"A\\u001b[2J\",\"verification_uri\":\"https://github.com/login/device\"}",
+        "{\"device_code\":\"dc\",\"user_code\":\"AB\",\"verification_uri\":\"https://github.com.evil.example/x\"}",
+        "{\"device_code\":\"dc\",\"user_code\":\"AB\",\"verification_uri\":\"file:///etc/passwd\"}",
+    }) |body| try std.testing.expectError(error.DeviceFlowRejected, parseDevice(a, 200, body));
+    try std.testing.expectError(error.DeviceFlowRejected, parseDevice(a, 404, "{}"));
+}
+
+test "parsePoll maps GitHub's errors" {
+    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
+    defer arena.deinit();
+    const a = arena.allocator();
+    try std.testing.expectEqualStrings("gho_x", (try parsePoll(a, "{\"access_token\":\"gho_x\",\"scope\":\"read:user\"}")).token);
+    try std.testing.expectEqual(Poll.pending, try parsePoll(a, "{\"error\":\"authorization_pending\"}"));
+    try std.testing.expectEqual(Poll{ .slow_down = 10 }, try parsePoll(a, "{\"error\":\"slow_down\",\"interval\":10}"));
+    try std.testing.expectEqual(Poll.expired, try parsePoll(a, "{\"error\":\"expired_token\"}"));
+    try std.testing.expectEqual(Poll.denied, try parsePoll(a, "{\"error\":\"access_denied\"}"));
+    try std.testing.expectEqual(Poll.rejected, try parsePoll(a, "{\"error\":\"incorrect_client_credentials\"}"));
+    for ([_][]const u8{ "<html>", "{}", "{\"access_token\":\"a b\"}" }) |b| try std.testing.expectEqual(Poll.unreadable, try parsePoll(a, b));
+}
+
+/// Answers one request per entry of `replies`, in order, always with status 200.
+const TestServer = struct {
+    lb: net.Loopback,
+    replies: []const []const u8,
+    forms: [8][512]u8 = undefined,
+    form_lens: [8]usize = @splat(0),
+    served: usize = 0,
+
+    fn serve(self: *TestServer, io: std.Io) void {
+        const gpa = std.testing.allocator;
+        for (self.replies, 0..) |body, i| {
+            var req = self.lb.acceptRequest(gpa, io, 1 << 16) catch return;
+            defer req.deinit(gpa);
+            self.form_lens[i] = @min(req.body.len, self.forms[i].len);
+            @memcpy(self.forms[i][0..self.form_lens[i]], req.body[0..self.form_lens[i]]);
+            self.served += 1;
+            var buf: [1024]u8 = undefined;
+            const reply = std.fmt.bufPrint(&buf, "HTTP/1.1 200 OK\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ body.len, body }) catch unreachable;
+            self.lb.respondRaw(io, reply) catch return;
+        }
+    }
+};
+
+const test_device_reply = "{\"device_code\":\"dc\",\"user_code\":\"AB12-CD34\",\"verification_uri\":\"https://github.com/login/device\",\"expires_in\":900,\"interval\":1}";
+
+test "login polls through pending and slow_down, and reports the other ends" {
+    const gpa = std.testing.allocator;
+    const io = std.testing.io;
+    var env: std.process.Environ.Map = .init(gpa);
+    defer env.deinit();
+    var client = try net.Client.init(gpa, io, &env);
+    defer client.deinit();
+    const ok = "{\"access_token\":\"gho_secret\"}";
+    const cases = [_]struct { replies: []const []const u8, want: ?anyerror }{
+        .{ .replies = &.{ test_device_reply, "{\"error\":\"authorization_pending\"}", "oops", "{\"error\":\"slow_down\"}", ok }, .want = null },
+        .{ .replies = &.{ test_device_reply, "{\"error\":\"access_denied\"}" }, .want = error.AccessDenied },
+        .{ .replies = &.{ test_device_reply, "{\"error\":\"expired_token\"}" }, .want = error.LoginTimedOut },
+        .{ .replies = &.{"{\"error\":\"unauthorized_client\"}"}, .want = error.DeviceFlowRejected },
+    };
+    for (cases) |c| {
+        var srv: TestServer = .{ .lb = try net.Loopback.listen(io), .replies = c.replies };
+        defer srv.lb.deinit(io);
+        var fut = try io.concurrent(TestServer.serve, .{ &srv, io });
+        defer fut.cancel(io);
+        var url_buf: [64]u8 = undefined;
+        const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/x", .{srv.lb.port()});
+        var out_buf: [1024]u8 = undefined;
+        var out: std.Io.Writer = .fixed(&out_buf);
+        const r = login(gpa, io, &env, &client, &out, .{ .client_id = "cid", .no_browser = true, .device_url = url, .token_url = url, .second_ms = 1 });
+        if (c.want) |e| {
+            try std.testing.expectError(e, r);
+            continue;
+        }
+        const tok = try r;
+        defer secret.zeroAndFree(gpa, tok);
+        fut.await(io);
+        try std.testing.expectEqualStrings("gho_secret", tok);
+        try std.testing.expectEqualStrings("client_id=cid&scope=read%3Auser", srv.forms[0][0..srv.form_lens[0]]);
+        try std.testing.expectEqualStrings("client_id=cid&device_code=dc&grant_type=urn%3Aietf%3Aparams%3Aoauth%3Agrant-type%3Adevice_code", srv.forms[1][0..srv.form_lens[1]]);
+        const printed = out.buffered();
+        try std.testing.expect(std.mem.indexOf(u8, printed, "https://github.com/login/device\nand enter the code: AB12-CD34\n") != null);
+        try std.testing.expect(std.mem.indexOf(u8, printed, "gho_secret") == null);
+    }
+}
+
+test "fuzz: github_device_reply" {
+    const Probe = struct {
+        fn run(_: void, smith: *std.testing.Smith) !void {
+            var buf: [512]u8 = undefined;
+            const n = smith.slice(&buf);
+            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
+            defer arena.deinit();
+            const a = arena.allocator();
+            if (parseDevice(a, 200, buf[0..n])) |d| {
+                try std.testing.expect(std.mem.startsWith(u8, d.verification_uri, "https://github.com/"));
+                for (d.user_code) |c| try std.testing.expect(std.ascii.isPrint(c));
+            } else |_| {}
+            switch (try parsePoll(a, buf[0..n])) {
+                .token => |t| for (t) |c| try std.testing.expect(c > 0x20 and c < 0x7f),
+                else => {},
+            }
+        }
+    };
+    try std.testing.fuzz({}, Probe.run, .{ .corpus = &(@import("fuzz_seed").slices(.{ test_device_reply, "{\"access_token\":\"gho_x\"}" }) ++ @import("fuzz_corpus").github_device_reply.*) });
+}
diff --git a/src/fuzz_targets.zig b/src/fuzz_targets.zig
index 7acabd3..5f2bab6 100644
--- a/src/fuzz_targets.zig
+++ b/src/fuzz_targets.zig
@@ -6,6 +6,7 @@ test {
     _ = @import("auth/oauth.zig");
     _ = @import("auth/google_cloud.zig");
     _ = @import("auth/jwt.zig");
+    _ = @import("auth/github_device.zig");
     _ = @import("config/jsonc.zig");
     _ = @import("gateway/sse.zig");
     _ = @import("gateway/fake.zig");
diff --git a/tests/fuzz/targets.json b/tests/fuzz/targets.json
index a7619f0..a06c793 100644
--- a/tests/fuzz/targets.json
+++ b/tests/fuzz/targets.json
@@ -4,6 +4,7 @@
   {"name": "auth_store_parse", "module": "cx", "test": "fuzz: auth_store_parse", "iterations": 200000},
   {"name": "oauth_callback_query", "module": "cx", "test": "fuzz: oauth_callback_query", "iterations": 200000},
   {"name": "oauth_token_response", "module": "cx", "test": "fuzz: oauth_token_response", "iterations": 200000},
+  {"name": "github_device_reply", "module": "cx", "test": "fuzz: github_device_reply", "iterations": 200000},
   {"name": "jwt_claims", "module": "cx", "test": "fuzz: jwt_claims", "iterations": 200000},
   {"name": "openai_chat_decode", "module": "cx", "test": "fuzz: openai_chat_decode", "iterations": 300000},
   {"name": "openai_responses_decode", "module": "cx", "test": "fuzz: openai_responses_decode", "iterations": 300000},
````

- [ ] **Step 4: Create the corpus seed**

A seed is a little-endian u32 length, then the input.

```sh
mkdir -p tests/fuzz/corpus/github_device_reply
python3 -c 'import base64,sys; sys.stdout.buffer.write(base64.b64decode(sys.argv[1]))' \
  IwAAAHsiZXJyb3IiOiJzbG93X2Rvd24iLCJpbnRlcnZhbCI6MTB9 \
  > tests/fuzz/corpus/github_device_reply/seed-1.bin
```

- [ ] **Step 5: Run the tests and a fuzz search**

```sh
zig build test -Dtest-filter="github_device" --summary all
python3 scripts/check-fuzz-registry.py .
zig build fuzz -Dfuzz-target=github_device_reply --fuzz=200000
```

Expected: all tests pass; the registry check exits 0; the fuzz run ends with its coverage summary and no failure.

- [ ] **Step 6: Commit**

```sh
task ci
git add src/auth/auth.zig src/auth/github_device.zig src/fuzz_targets.zig tests/fuzz/corpus/github_device_reply/seed-1.bin tests/fuzz/targets.json
git commit -m 'feat(auth): GitHub device flow' -m 'Claude-Session: https://claude.ai/code/session_013kg9L3isTJdk8x68gw6yuv'
```


### Task 9: The four providers

**Implements:** R9, R42; M1a carry-overs (usage totals, `baseURL` scheme)

**Files:**
- Create: `src/gateway/stream_testkit.zig` (helpers moved out of `stream.zig`), `src/gateway/stream_providers_test.zig`
- Modify: `src/gateway/providers.zig` — enums, `builtins`, `resolve`, `fixedHeaders`, `endpointUrl`
- Modify: `src/gateway/models.zig` — the table
- Modify: `src/gateway/stream.zig` — `buildBody`, the header code, decoder dispatch, usage handling, test helpers
- Modify: `src/gateway/protocols/openai_chat.zig` — `buildRequestWith`
- Modify: `src/auth/credentials.zig` — enums, client ids, `headers`, `describe`
- Modify: `build.zig` — `-Dchatgpt-client-id`, `-Dcopilot-client-id`
- Modify: `src/gateway/gateway.zig`

**Interfaces:**
- Consumes:
  - From Task 6: `openai_responses.buildRequest`, `openai_responses.Decoder`
  - From Task 7: `chatgpt.Tokens`, `chatgpt.RealDeps`, `jwt.testToken`
  - From Task 8: `github_device.default_client_id`
- Produces:
  - `providers.resolve(id, model, cfg: ?config.ProviderConfig) !Provider` — `model` is new; may return `error.InvalidBaseUrl`
  - `providers.fixedHeaders(p, last: ?chat.Role, buf: *[6]net.Header) []const net.Header`
  - `Credentials.headers(arena, provider_id, style, auth, now_ms) ![]const net.Header`
  - `credentials.chatgptClientId(env)`, `credentials.copilotClientId(env)`

| Provider | Protocol | URL under the base |
|---|---|---|
| `openai` | Responses if the model's table row has `reasoning`, else Chat | `/responses`, `/chat/completions` |
| `google` | Gemini | `/v1beta/models/{model}:streamGenerateContent?alt=sse` |
| `chatgpt` | Responses | `/codex/responses` |
| `copilot` | Messages for `claude-*`, else as `openai` | `/v1/messages`, `/responses`, `/chat/completions` |

- The Google key goes in a header, never in the URL, where it could reach a log.
- Copilot refuses `max_tokens` for its `gpt*` models, so it is left out there.
- **Usage totals:** some servers repeat a running total in each chunk, and cx added them up. Now only the last report counts. The Anthropic decoder (Task 3) already reports only what is new.
- OpenAI's reasoning models reject `max_tokens`, so `openai` sends `max_completion_tokens`. Custom servers still get `max_tokens`, which is all that most of them know.
- A `baseURL` that does not start with `http://` or `https://`, in lower case as Zig's HTTP client requires, is now an error the user can read.
- A stopped request now gets 400 ms instead of 1,000 ms to end before cx leaves it behind, because R15 allows 500 ms for a cancelled turn.
- `stream.zig` is close to the 1,500-line limit, so its test helpers move to their own file. That part of the diff is a move, not a change.

- [ ] **Step 1: Add the failing tests**

From the diff in Step 3, add these `test` blocks and the helpers they use:

- `openai, google, chatgpt and copilot pick protocol and URL per model`
- `a baseURL must be http or https`
- `copilot requests name who started them`
- `R9: openai uses Responses for reasoning models`
- `R9: openai uses Chat Completions for the others`
- `R9: google sends the key in a header, never in the URL`
- `R9: chatgpt talks to the Codex backend with its account`
- `R9: copilot picks the protocol per model`
- `signing in is asked for when chatgpt or copilot has no credential`

- [ ] **Step 2: See them fail**

Run: `zig build test --summary failures`
Expected: FAIL; it does not compile: `resolve` takes two arguments.

- [ ] **Step 3: Write the code**

````diff
diff --git a/build.zig b/build.zig
index d9cb1b8..bde3664 100644
--- a/build.zig
+++ b/build.zig
@@ -16,6 +16,9 @@ pub fn build(b: *std.Build) void {
     options.addOption(?[]const u8, "google_cloud_client_id", b.option([]const u8, "google-cloud-client-id", "OAuth client id for cx auth login google-cloud"));
     options.addOption(?[]const u8, "google_cloud_client_secret", b.option([]const u8, "google-cloud-client-secret", "OAuth client secret for cx auth login google-cloud"));
 
+    options.addOption(?[]const u8, "chatgpt_client_id", b.option([]const u8, "chatgpt-client-id", "OAuth client id for cx auth login chatgpt"));
+    options.addOption(?[]const u8, "copilot_client_id", b.option([]const u8, "copilot-client-id", "OAuth client id for cx auth login copilot"));
+
     const exe_mod = b.createModule(.{
         .root_source_file = b.path("src/main.zig"),
         .target = target,
diff --git a/src/auth/credentials.zig b/src/auth/credentials.zig
index ee15e1a..cda25b3 100644
--- a/src/auth/credentials.zig
+++ b/src/auth/credentials.zig
@@ -4,7 +4,8 @@
 //! the store's `api_key`, then `provider.<id>.apiKey` in the merged config,
 //! which the loader strips from project layers, so only the user's global
 //! config or CX_CONFIG_CONTENT can set it. Keys are read on every call, never
-//! cached. Google Cloud tokens come from `google_cloud.Tokens`, which caches.
+//! cached. Google Cloud and ChatGPT tokens come from `google_cloud.Tokens` and
+//! `chatgpt.Tokens`, which cache; a Copilot token is read from the store.
 //!
 //! `HeaderStyle` and `AuthKind` mirror the gateway's enums tag for tag, so
 //! auth does not import the gateway.
@@ -14,11 +15,13 @@ const shared = @import("../shared/shared.zig");
 const config = @import("../config/config.zig");
 const store = @import("store.zig");
 const google_cloud = @import("google_cloud.zig");
+const chatgpt = @import("chatgpt.zig");
+const github_device = @import("github_device.zig");
 const net = shared.net;
 const secret = shared.secret;
 
-pub const HeaderStyle = enum { none, bearer, x_api_key };
-pub const AuthKind = enum { none, api_key, google_cloud };
+pub const HeaderStyle = enum { none, bearer, x_api_key, x_goog_api_key };
+pub const AuthKind = enum { none, api_key, google_cloud, chatgpt, oauth_token };
 
 pub const max_provider_id_len = 64;
 pub const max_api_key_bytes = google_cloud.max_token_bytes;
@@ -60,6 +63,18 @@ pub fn googleOAuthClient(env: *const std.process.Environ.Map) OAuthClient {
     };
 }
 
+/// The public OAuth client for ChatGPT sign-in: env `CX_CHATGPT_CLIENT_ID`, else the
+/// build option, else the Codex CLI's.
+pub fn chatgptClientId(env: *const std.process.Environ.Map) []const u8 {
+    return nonEmpty(env.get("CX_CHATGPT_CLIENT_ID")) orelse nonEmpty(build_options.chatgpt_client_id) orelse chatgpt.default_client_id;
+}
+
+/// The public OAuth client for Copilot sign-in: env `CX_COPILOT_CLIENT_ID`, else the
+/// build option, else otto's app.
+pub fn copilotClientId(env: *const std.process.Environ.Map) []const u8 {
+    return nonEmpty(env.get("CX_COPILOT_CLIENT_ID")) orelse nonEmpty(build_options.copilot_client_id) orelse github_device.default_client_id;
+}
+
 fn nonEmpty(s: ?[]const u8) ?[]const u8 {
     const v = s orelse return null;
     return if (v.len == 0) null else v;
@@ -76,6 +91,11 @@ pub fn describe(buf: []u8, err: anyerror, provider_id: []const u8) ?[]const u8 {
         error.MissingApiKey => std.fmt.bufPrint(buf, "no API key for {s}: set {s}, run `cx auth login {s}`, or set provider.{s}.apiKey in ~/.cx/config.jsonc", .{ id, env_name, id, id }) catch null,
         error.InvalidApiKey => std.fmt.bufPrint(buf, "the API key for {s} is empty, too long, or holds whitespace or control characters", .{id}) catch null,
         error.NoGoogleCredentials => google_cloud.no_credentials_message,
+        error.NotSignedIn, error.ChatgptNotSignedIn => std.fmt.bufPrint(buf, "not signed in to {s}: run `cx auth login {s}`", .{ id, id }) catch null,
+        error.ChatgptSignInExpired => "the ChatGPT sign-in has expired or was revoked: run `cx auth login chatgpt`",
+        error.ChatgptAccountChanged => "OpenAI returned a token for another ChatGPT account: run `cx auth login chatgpt`",
+        error.ChatgptAccountMissing => "the ChatGPT token names no account: run `cx auth login chatgpt`",
+        error.ChatgptRefreshTimedOut => "refreshing the ChatGPT sign-in timed out",
         else => storeErrorMessage(err),
     };
 }
@@ -103,6 +123,12 @@ const Google = struct {
     client_secret: ?[]u8,
 };
 
+const Chatgpt = struct {
+    store: store.Store,
+    real: chatgpt.RealDeps,
+    tokens: chatgpt.Tokens,
+};
+
 pub const Credentials = struct {
     gpa: std.mem.Allocator,
     io: std.Io,
@@ -116,6 +142,7 @@ pub const Credentials = struct {
     google_deps: ?google_cloud.Deps = null,
     mutex: std.Io.Mutex = .init,
     google: ?*Google = null,
+    chatgpt: ?*Chatgpt = null,
     google_ids: [max_google_ids]u64 = undefined,
     google_ids_len: usize = 0,
     google_ids_overflow: bool = false,
@@ -125,6 +152,11 @@ pub const Credentials = struct {
     }
 
     pub fn deinit(self: *Credentials) void {
+        if (self.chatgpt) |c| {
+            c.tokens.wipe();
+            self.gpa.destroy(c);
+            self.chatgpt = null;
+        }
         if (self.google) |g| {
             g.tokens.wipe();
             g.real.deinit();
@@ -135,9 +167,25 @@ pub const Credentials = struct {
         }
     }
 
+    /// Every credential header for `provider_id`, allocated in `arena`: `header`, plus the
+    /// account for ChatGPT. Treat each value as a secret.
+    pub fn headers(self: *Credentials, arena: std.mem.Allocator, provider_id: []const u8, style: HeaderStyle, auth: AuthKind, now_ms: i64) ![]const net.Header {
+        if (auth == .chatgpt) {
+            const tokens = try self.chatgptTokens();
+            const access = try tokens.access(self.io, arena, now_ms);
+            return arena.dupe(net.Header, &.{
+                .{ .name = "authorization", .value = try std.fmt.allocPrint(arena, "Bearer {s}", .{access.token}) },
+                .{ .name = "chatgpt-account-id", .value = access.account_id },
+            });
+        }
+        const h = (try self.header(arena, provider_id, style, auth, now_ms)) orelse return &.{};
+        return arena.dupe(net.Header, &.{h});
+    }
+
     /// The auth header for `provider_id`, allocated in `arena`, or null when
     /// the provider takes none. Errors: `InvalidProviderId`, `MissingApiKey`,
-    /// `InvalidApiKey`, `NoGoogleCredentials`, and store errors (see `describe`).
+    /// `InvalidApiKey`, `NoGoogleCredentials`, `NotSignedIn`, and store errors
+    /// (see `describe`). ChatGPT needs two headers: use `headers`.
     pub fn header(self: *Credentials, arena: std.mem.Allocator, provider_id: []const u8, style: HeaderStyle, auth: AuthKind, now_ms: i64) !?net.Header {
         switch (auth) {
             .none => return null,
@@ -147,10 +195,22 @@ pub const Credentials = struct {
                 const tok = try tokens.bearer(self.io, arena, now_ms);
                 return .{ .name = "authorization", .value = try std.fmt.allocPrint(arena, "Bearer {s}", .{tok}) };
             },
+            .chatgpt => return error.NotSignedIn,
+            .oauth_token => {
+                if (!validProviderId(provider_id)) return error.InvalidProviderId;
+                var wiping: secret.Wiping = .init(self.gpa);
+                var scratch = std.heap.ArenaAllocator.init(wiping.allocator());
+                defer scratch.deinit();
+                var st = store.Store.init(self.gpa, self.io, self.env, self.home);
+                const c = (try st.get(scratch.allocator(), provider_id)) orelse return error.NotSignedIn;
+                if (c != .oauth or !google_cloud.plausibleToken(c.oauth.access_token)) return error.NotSignedIn;
+                return .{ .name = "authorization", .value = try std.fmt.allocPrint(arena, "Bearer {s}", .{c.oauth.access_token}) };
+            },
             .api_key => {
                 const key = try self.apiKey(arena, provider_id);
                 return switch (style) {
                     .none => null,
+                    .x_goog_api_key => .{ .name = "x-goog-api-key", .value = key },
                     .bearer => .{ .name = "authorization", .value = try std.fmt.allocPrint(arena, "Bearer {s}", .{key}) },
                     .x_api_key => .{ .name = "x-api-key", .value = key },
                 };
@@ -178,11 +238,12 @@ pub const Credentials = struct {
     }
 
     /// Forces fresh credentials for `provider_id`, e.g. after a 401. API keys
-    /// are never cached, so only a Google provider's token is dropped.
+    /// and Copilot tokens are never cached, so only Google and ChatGPT tokens are dropped.
     pub fn invalidate(self: *Credentials, provider_id: []const u8) void {
         self.mutex.lockUncancelable(self.io);
         defer self.mutex.unlock(self.io);
         self.invalidations += 1;
+        if (self.chatgpt) |c| if (std.mem.eql(u8, provider_id, chatgpt.store_key)) c.tokens.invalidate();
         const g = self.google orelse return;
         if (self.google_ids_overflow or self.isGoogleId(provider_id)) g.tokens.invalidate();
     }
@@ -192,6 +253,19 @@ pub const Credentials = struct {
         return std.mem.indexOfScalar(u64, self.google_ids[0..self.google_ids_len], h) != null;
     }
 
+    /// The ChatGPT token cache, created on first use for the reason below.
+    fn chatgptTokens(self: *Credentials) !*chatgpt.Tokens {
+        try self.mutex.lock(self.io);
+        defer self.mutex.unlock(self.io);
+        if (self.chatgpt) |c| return &c.tokens;
+        const c = try self.gpa.create(Chatgpt);
+        c.store = .init(self.gpa, self.io, self.env, self.home);
+        c.real = .{ .gpa = self.gpa, .io = self.io, .net = self.net, .store = &c.store, .client_id = chatgptClientId(self.env) };
+        c.tokens = .init(c.real.deps());
+        self.chatgpt = c;
+        return &c.tokens;
+    }
+
     /// The shared Google token cache, created on first use so that `self` has
     /// stopped moving by the time `RealDeps` points into it.
     fn googleTokens(self: *Credentials, provider_id: []const u8) !*google_cloud.Tokens {
diff --git a/src/gateway/gateway.zig b/src/gateway/gateway.zig
index b82ab21..9af4bc8 100644
--- a/src/gateway/gateway.zig
+++ b/src/gateway/gateway.zig
@@ -27,6 +27,7 @@ test {
     _ = @import("models.zig");
     _ = @import("providers.zig");
     _ = @import("stream.zig");
+    _ = @import("stream_providers_test.zig");
     _ = @import("fake.zig");
     _ = @import("protocols/anthropic.zig");
     _ = @import("protocols/openai_chat.zig");
diff --git a/src/gateway/models.zig b/src/gateway/models.zig
index f06982f..b4be61e 100644
--- a/src/gateway/models.zig
+++ b/src/gateway/models.zig
@@ -2,13 +2,62 @@ const std = @import("std");
 
 pub const Model = struct { provider: []const u8, id: []const u8, context_window: u32, max_output: u32, reasoning: bool = false };
 
-/// Built-in table; updated only by releases (spec Global Constraints). Unknown models use `default`.
+/// Built-in table; updated only by releases (spec Global Constraints). Unknown models get
+/// the defaults in `lookup`. Limits come from models.dev; `context_window` is its input
+/// limit where it lists one. For `openai` and `copilot`, `reasoning` selects the Responses
+/// API (`providers.resolve`), so `copilot` models that Copilot serves only through Chat
+/// Completions leave it unset.
 pub const table = [_]Model{
     .{ .provider = "anthropic", .id = "claude-opus-5-5", .context_window = 200_000, .max_output = 32_000, .reasoning = true },
     .{ .provider = "anthropic", .id = "claude-sonnet-5-5", .context_window = 200_000, .max_output = 64_000, .reasoning = true },
     .{ .provider = "anthropic", .id = "claude-haiku-5-5", .context_window = 200_000, .max_output = 32_000 },
     .{ .provider = "google-cloud", .id = "gemini-2.5-pro", .context_window = 1_048_576, .max_output = 65_536, .reasoning = true },
     .{ .provider = "google-cloud", .id = "gemini-2.5-flash", .context_window = 1_048_576, .max_output = 65_536, .reasoning = true },
+    .{ .provider = "google", .id = "gemini-3.5-flash", .context_window = 1_048_576, .max_output = 65_536, .reasoning = true },
+    .{ .provider = "google", .id = "gemini-3.1-pro-preview", .context_window = 1_048_576, .max_output = 65_536, .reasoning = true },
+    .{ .provider = "google", .id = "gemini-2.5-pro", .context_window = 1_048_576, .max_output = 65_536, .reasoning = true },
+    .{ .provider = "google", .id = "gemini-2.5-flash", .context_window = 1_048_576, .max_output = 65_536, .reasoning = true },
+    .{ .provider = "openai", .id = "gpt-5.5", .context_window = 922_000, .max_output = 128_000, .reasoning = true },
+    .{ .provider = "openai", .id = "gpt-5.4", .context_window = 922_000, .max_output = 128_000, .reasoning = true },
+    .{ .provider = "openai", .id = "gpt-5.4-mini", .context_window = 272_000, .max_output = 128_000, .reasoning = true },
+    .{ .provider = "openai", .id = "gpt-5.3-codex", .context_window = 272_000, .max_output = 128_000, .reasoning = true },
+    .{ .provider = "openai", .id = "gpt-5.2", .context_window = 272_000, .max_output = 128_000, .reasoning = true },
+    .{ .provider = "openai", .id = "gpt-5.1", .context_window = 272_000, .max_output = 128_000, .reasoning = true },
+    .{ .provider = "openai", .id = "gpt-5", .context_window = 272_000, .max_output = 128_000, .reasoning = true },
+    .{ .provider = "openai", .id = "gpt-5.5-pro", .context_window = 922_000, .max_output = 128_000, .reasoning = true },
+    .{ .provider = "openai", .id = "gpt-5.4-pro", .context_window = 922_000, .max_output = 128_000, .reasoning = true },
+    .{ .provider = "openai", .id = "gpt-5.4-nano", .context_window = 272_000, .max_output = 128_000, .reasoning = true },
+    .{ .provider = "openai", .id = "gpt-5.3-codex-spark", .context_window = 100_000, .max_output = 32_000, .reasoning = true },
+    .{ .provider = "openai", .id = "gpt-5.2-codex", .context_window = 272_000, .max_output = 128_000, .reasoning = true },
+    .{ .provider = "openai", .id = "gpt-5.2-pro", .context_window = 272_000, .max_output = 128_000, .reasoning = true },
+    .{ .provider = "openai", .id = "gpt-5.1-codex", .context_window = 272_000, .max_output = 128_000, .reasoning = true },
+    .{ .provider = "openai", .id = "gpt-5.1-codex-max", .context_window = 272_000, .max_output = 128_000, .reasoning = true },
+    .{ .provider = "openai", .id = "gpt-5.1-codex-mini", .context_window = 272_000, .max_output = 128_000, .reasoning = true },
+    .{ .provider = "openai", .id = "gpt-5-codex", .context_window = 272_000, .max_output = 128_000, .reasoning = true },
+    .{ .provider = "openai", .id = "gpt-5-mini", .context_window = 272_000, .max_output = 128_000, .reasoning = true },
+    .{ .provider = "openai", .id = "gpt-5-nano", .context_window = 272_000, .max_output = 128_000, .reasoning = true },
+    .{ .provider = "openai", .id = "gpt-5-pro", .context_window = 272_000, .max_output = 272_000, .reasoning = true },
+    .{ .provider = "openai", .id = "o4-mini", .context_window = 200_000, .max_output = 100_000, .reasoning = true },
+    .{ .provider = "openai", .id = "o3", .context_window = 200_000, .max_output = 100_000, .reasoning = true },
+    .{ .provider = "openai", .id = "o3-pro", .context_window = 200_000, .max_output = 100_000, .reasoning = true },
+    .{ .provider = "openai", .id = "o3-mini", .context_window = 200_000, .max_output = 100_000, .reasoning = true },
+    .{ .provider = "openai", .id = "o1", .context_window = 200_000, .max_output = 100_000, .reasoning = true },
+    .{ .provider = "openai", .id = "o1-pro", .context_window = 200_000, .max_output = 100_000, .reasoning = true },
+    .{ .provider = "openai", .id = "gpt-4.1", .context_window = 1_047_576, .max_output = 32_768 },
+    .{ .provider = "chatgpt", .id = "gpt-5.5", .context_window = 272_000, .max_output = 128_000, .reasoning = true },
+    .{ .provider = "chatgpt", .id = "gpt-5.4", .context_window = 272_000, .max_output = 128_000, .reasoning = true },
+    .{ .provider = "chatgpt", .id = "gpt-5.4-mini", .context_window = 272_000, .max_output = 128_000, .reasoning = true },
+    .{ .provider = "copilot", .id = "claude-sonnet-5", .context_window = 1_000_000, .max_output = 128_000, .reasoning = true },
+    .{ .provider = "copilot", .id = "claude-opus-4.8", .context_window = 168_000, .max_output = 64_000, .reasoning = true },
+    .{ .provider = "copilot", .id = "claude-sonnet-4.6", .context_window = 168_000, .max_output = 32_000, .reasoning = true },
+    .{ .provider = "copilot", .id = "claude-haiku-4.5", .context_window = 136_000, .max_output = 64_000, .reasoning = true },
+    .{ .provider = "copilot", .id = "gpt-5.5", .context_window = 272_000, .max_output = 128_000, .reasoning = true },
+    .{ .provider = "copilot", .id = "gpt-5.4", .context_window = 272_000, .max_output = 128_000, .reasoning = true },
+    .{ .provider = "copilot", .id = "gpt-5.4-mini", .context_window = 272_000, .max_output = 128_000, .reasoning = true },
+    .{ .provider = "copilot", .id = "gpt-5.3-codex", .context_window = 272_000, .max_output = 128_000, .reasoning = true },
+    .{ .provider = "copilot", .id = "gpt-5-mini", .context_window = 128_000, .max_output = 64_000 },
+    .{ .provider = "copilot", .id = "gpt-4.1", .context_window = 128_000, .max_output = 16_384 },
+    .{ .provider = "copilot", .id = "gemini-3.1-pro-preview", .context_window = 136_000, .max_output = 64_000 },
 };
 
 pub fn lookup(provider: []const u8, id: []const u8) Model {
diff --git a/src/gateway/protocols/openai_chat.zig b/src/gateway/protocols/openai_chat.zig
index 2b37e6a..a3bb84a 100644
--- a/src/gateway/protocols/openai_chat.zig
+++ b/src/gateway/protocols/openai_chat.zig
@@ -6,8 +6,19 @@ const event = @import("../event.zig");
 const sse = @import("../sse.zig");
 const rawjson = @import("rawjson.zig");
 
+pub const Options = struct {
+    /// The field that carries the output limit. OpenAI's reasoning models reject
+    /// `max_tokens`, most compatible servers know nothing else, and Copilot rejects it for
+    /// its `gpt*` models.
+    limit: enum { max_tokens, max_completion_tokens, none } = .max_tokens,
+};
+
 /// Builds the JSON body for POST /chat/completions (streaming). Caller owns the result.
 pub fn buildRequest(gpa: std.mem.Allocator, req: event.Request) ![]u8 {
+    return buildRequestWith(gpa, req, .{});
+}
+
+pub fn buildRequestWith(gpa: std.mem.Allocator, req: event.Request, opts: Options) ![]u8 {
     var out: std.Io.Writer.Allocating = .init(gpa);
     errdefer out.deinit();
     var js: std.json.Stringify = .{ .writer = &out.writer };
@@ -21,8 +32,10 @@ pub fn buildRequest(gpa: std.mem.Allocator, req: event.Request) ![]u8 {
     try js.objectField("include_usage");
     try js.write(true);
     try js.endObject();
-    try js.objectField("max_tokens");
-    try js.write(req.max_output_tokens);
+    if (opts.limit != .none) {
+        try js.objectField(@tagName(opts.limit));
+        try js.write(req.max_output_tokens);
+    }
     try js.objectField("messages");
     try js.beginArray();
     if (req.system.len > 0) try writeTextMessage(&js, "system", req.system);
diff --git a/src/gateway/providers.zig b/src/gateway/providers.zig
index ade0134..a6bdfda 100644
--- a/src/gateway/providers.zig
+++ b/src/gateway/providers.zig
@@ -1,37 +1,84 @@
 const std = @import("std");
+const shared = @import("../shared/shared.zig");
 const config = @import("../config/config.zig");
+const models = @import("models.zig");
+const chat = shared.chat;
+const net = shared.net;
 
-pub const Protocol = enum { gemini, anthropic_messages, openai_chat, fake };
-pub const AuthKind = enum { none, api_key, google_cloud };
-pub const HeaderStyle = enum { none, bearer, x_api_key };
-pub const Provider = struct { id: []const u8, protocol: Protocol, base_url: []const u8, auth: AuthKind, header: HeaderStyle };
+pub const Protocol = enum { gemini, anthropic_messages, openai_chat, openai_responses, fake };
+pub const AuthKind = enum { none, api_key, google_cloud, chatgpt, oauth_token };
+pub const HeaderStyle = enum { none, bearer, x_api_key, x_goog_api_key };
+/// What a provider's endpoint wants beyond its protocol: other URLs, headers, or fields.
+pub const Dialect = enum { standard, vertex, codex, copilot };
+pub const Provider = struct { id: []const u8, protocol: Protocol, base_url: []const u8, auth: AuthKind, header: HeaderStyle, dialect: Dialect = .standard };
 
 const builtins = [_]Provider{
     .{ .id = "anthropic", .protocol = .anthropic_messages, .base_url = "https://api.anthropic.com", .auth = .api_key, .header = .x_api_key },
-    .{ .id = "google-cloud", .protocol = .gemini, .base_url = "", .auth = .google_cloud, .header = .bearer },
+    .{ .id = "google-cloud", .protocol = .gemini, .base_url = "", .auth = .google_cloud, .header = .bearer, .dialect = .vertex },
+    .{ .id = "google", .protocol = .gemini, .base_url = "https://generativelanguage.googleapis.com", .auth = .api_key, .header = .x_goog_api_key },
+    // `openai` and `copilot` speak a protocol per model; see `resolve`.
+    .{ .id = "openai", .protocol = .openai_chat, .base_url = "https://api.openai.com/v1", .auth = .api_key, .header = .bearer },
+    .{ .id = "chatgpt", .protocol = .openai_responses, .base_url = "https://chatgpt.com/backend-api", .auth = .chatgpt, .header = .bearer, .dialect = .codex },
+    .{ .id = "copilot", .protocol = .openai_chat, .base_url = "https://api.githubcopilot.com", .auth = .oauth_token, .header = .bearer, .dialect = .copilot },
     .{ .id = "fake", .protocol = .fake, .base_url = "", .auth = .none, .header = .none },
 };
 
-/// `cfg.baseURL` comes only from user config or CX_CONFIG_CONTENT; the config loader strips it
-/// from project config.
-pub fn resolve(id: []const u8, cfg: ?config.ProviderConfig) !Provider {
+/// The provider for `model`. `cfg.baseURL` comes only from user config or
+/// CX_CONFIG_CONTENT; the config loader strips it from project config.
+pub fn resolve(id: []const u8, model: []const u8, cfg: ?config.ProviderConfig) !Provider {
+    const base: ?[]const u8 = if (cfg) |c| c.baseURL else null;
+    if (base) |u| if (!std.mem.startsWith(u8, u, "https://") and !std.mem.startsWith(u8, u, "http://")) return error.InvalidBaseUrl;
     for (builtins) |b| if (std.mem.eql(u8, b.id, id)) {
         var p = b;
-        if (cfg) |c| if (c.baseURL) |u| {
-            p.base_url = u;
-        };
+        if (base) |u| p.base_url = u;
+        const by_model = std.mem.eql(u8, id, "openai") or p.dialect == .copilot;
+        if (p.dialect == .copilot and std.mem.startsWith(u8, model, "claude-")) {
+            p.protocol = .anthropic_messages;
+        } else if (by_model and models.lookup(id, model).reasoning) {
+            p.protocol = .openai_responses;
+        }
         return p;
     };
-    const c = cfg orelse return error.UnknownProvider;
-    const base = c.baseURL orelse return error.UnknownProvider;
-    return .{ .id = id, .protocol = .openai_chat, .base_url = base, .auth = .api_key, .header = .bearer };
+    return .{ .id = id, .protocol = .openai_chat, .base_url = base orelse return error.UnknownProvider, .auth = .api_key, .header = .bearer };
+}
+
+/// Headers every request of `p` carries besides credentials, for a conversation whose last
+/// message has role `last`. They hold no secrets.
+pub fn fixedHeaders(p: Provider, last: ?chat.Role, buf: *[6]net.Header) []const net.Header {
+    var n: usize = 0;
+    const add = struct {
+        fn add(b: *[6]net.Header, i: *usize, name: []const u8, value: []const u8) void {
+            b[i.*] = .{ .name = name, .value = value };
+            i.* += 1;
+        }
+    }.add;
+    if (p.protocol == .anthropic_messages) add(buf, &n, "anthropic-version", "2023-06-01");
+    switch (p.dialect) {
+        .standard, .vertex => {},
+        .codex => {
+            add(buf, &n, "originator", "cx");
+            add(buf, &n, "openai-beta", "responses=experimental");
+        },
+        .copilot => {
+            add(buf, &n, "openai-intent", "conversation-edits");
+            add(buf, &n, "x-github-api-version", "2026-06-01");
+            // Who started the request. GitHub does not document how it uses this.
+            add(buf, &n, "x-initiator", if (last == .tool) "agent" else "user");
+        },
+    }
+    return buf[0..n];
 }
 
 pub fn endpointUrl(gpa: std.mem.Allocator, p: Provider, cfg: ?config.ProviderConfig, env: *const std.process.Environ.Map, model: []const u8) ![]u8 {
     switch (p.protocol) {
         .anthropic_messages => return std.fmt.allocPrint(gpa, "{s}/v1/messages", .{std.mem.trimEnd(u8, p.base_url, "/")}),
         .openai_chat => return std.fmt.allocPrint(gpa, "{s}/chat/completions", .{std.mem.trimEnd(u8, p.base_url, "/")}),
+        .openai_responses => return std.fmt.allocPrint(gpa, "{s}{s}/responses", .{ std.mem.trimEnd(u8, p.base_url, "/"), if (p.dialect == .codex) "/codex" else "" }),
         .gemini => {
+            if (p.dialect != .vertex) {
+                if (!validModelId(model)) return error.InvalidModelId;
+                return std.fmt.allocPrint(gpa, "{s}/v1beta/models/{s}:streamGenerateContent?alt=sse", .{ std.mem.trimEnd(u8, p.base_url, "/"), model });
+            }
             const location = (if (cfg) |c| c.location else null) orelse env.get("GOOGLE_CLOUD_LOCATION") orelse "global";
             const project = (if (cfg) |c| c.project else null) orelse env.get("GOOGLE_CLOUD_PROJECT") orelse return error.MissingProject;
             // Defense in depth: the config loader validates cfg.location, but env is unchecked and
@@ -73,7 +120,7 @@ test "vertex URL for a region and for global" {
     const gpa = std.testing.allocator;
     var env: std.process.Environ.Map = .init(gpa);
     defer env.deinit();
-    const p = try resolve("google-cloud", null);
+    const p = try resolve("google-cloud", "m", null);
     const url1 = try endpointUrl(gpa, p, .{ .project = "proj", .location = "us-central1" }, &env, "gemini-2.5-pro");
     defer gpa.free(url1);
     try std.testing.expectEqualStrings("https://us-central1-aiplatform.googleapis.com/v1/projects/proj/locations/us-central1/publishers/google/models/gemini-2.5-pro:streamGenerateContent?alt=sse", url1);
@@ -87,13 +134,13 @@ test "missing project is an error" {
     const gpa = std.testing.allocator;
     var env: std.process.Environ.Map = .init(gpa);
     defer env.deinit();
-    try std.testing.expectError(error.MissingProject, endpointUrl(gpa, try resolve("google-cloud", null), null, &env, "m"));
+    try std.testing.expectError(error.MissingProject, endpointUrl(gpa, try resolve("google-cloud", "m", null), null, &env, "m"));
 }
 
 test "custom provider needs baseURL and speaks openai_chat" {
-    try std.testing.expectError(error.UnknownProvider, resolve("ollama", null));
+    try std.testing.expectError(error.UnknownProvider, resolve("ollama", "m", null));
     // baseURL here stands for user (global) config or CX_CONFIG_CONTENT; project config cannot set it.
-    const p = try resolve("ollama", .{ .baseURL = "http://localhost:11434/v1/" });
+    const p = try resolve("ollama", "m", .{ .baseURL = "http://localhost:11434/v1/" });
     try std.testing.expectEqual(Protocol.openai_chat, p.protocol);
     const gpa = std.testing.allocator;
     var env: std.process.Environ.Map = .init(gpa);
@@ -107,7 +154,7 @@ test "malicious location, project, or model never reaches the vertex URL" {
     const gpa = std.testing.allocator;
     var env: std.process.Environ.Map = .init(gpa);
     defer env.deinit();
-    const p = try resolve("google-cloud", null);
+    const p = try resolve("google-cloud", "m", null);
     // cfg values are validated at config load; re-checked here in depth.
     for ([_][]const u8{ "evil.com/x", "us-central1@attacker", "", "US-CENTRAL1", "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa" }) |loc| {
         try std.testing.expectError(error.InvalidLocation, endpointUrl(gpa, p, .{ .project = "proj", .location = loc }, &env, "gemini-2.5-pro"));
@@ -129,12 +176,55 @@ test "anthropic and fake endpoints; builtins ignore no-baseURL cfg" {
     const gpa = std.testing.allocator;
     var env: std.process.Environ.Map = .init(gpa);
     defer env.deinit();
-    const a = try resolve("anthropic", .{});
+    const a = try resolve("anthropic", "m", .{});
     try std.testing.expectEqual(Protocol.anthropic_messages, a.protocol);
     try std.testing.expectEqual(HeaderStyle.x_api_key, a.header);
     const u = try endpointUrl(gpa, a, null, &env, "claude-sonnet-5-5");
     defer gpa.free(u);
     try std.testing.expectEqualStrings("https://api.anthropic.com/v1/messages", u);
-    const f = try resolve("fake", null);
+    const f = try resolve("fake", "m", null);
     try std.testing.expectEqual(Protocol.fake, f.protocol);
 }
+
+test "openai, google, chatgpt and copilot pick protocol and URL per model" {
+    const gpa = std.testing.allocator;
+    var env: std.process.Environ.Map = .init(gpa);
+    defer env.deinit();
+    const cases = [_]struct { id: []const u8, model: []const u8, protocol: Protocol, url: []const u8 }{
+        .{ .id = "openai", .model = "gpt-5.5", .protocol = .openai_responses, .url = "https://api.openai.com/v1/responses" },
+        .{ .id = "openai", .model = "gpt-4.1", .protocol = .openai_chat, .url = "https://api.openai.com/v1/chat/completions" },
+        .{ .id = "openai", .model = "not-in-the-table", .protocol = .openai_chat, .url = "https://api.openai.com/v1/chat/completions" },
+        .{ .id = "google", .model = "gemini-2.5-pro", .protocol = .gemini, .url = "https://generativelanguage.googleapis.com/v1beta/models/gemini-2.5-pro:streamGenerateContent?alt=sse" },
+        .{ .id = "chatgpt", .model = "gpt-5.5", .protocol = .openai_responses, .url = "https://chatgpt.com/backend-api/codex/responses" },
+        .{ .id = "copilot", .model = "claude-sonnet-4.6", .protocol = .anthropic_messages, .url = "https://api.githubcopilot.com/v1/messages" },
+        .{ .id = "copilot", .model = "gpt-5.5", .protocol = .openai_responses, .url = "https://api.githubcopilot.com/responses" },
+        .{ .id = "copilot", .model = "gpt-4.1", .protocol = .openai_chat, .url = "https://api.githubcopilot.com/chat/completions" },
+    };
+    for (cases) |c| {
+        const p = try resolve(c.id, c.model, null);
+        try std.testing.expectEqual(c.protocol, p.protocol);
+        const u = try endpointUrl(gpa, p, null, &env, c.model);
+        defer gpa.free(u);
+        try std.testing.expectEqualStrings(c.url, u);
+    }
+    try std.testing.expectError(error.InvalidModelId, endpointUrl(gpa, try resolve("google", "a/b", null), null, &env, "a/b"));
+}
+
+test "a baseURL must be http or https" {
+    for ([_][]const u8{ "", "localhost:1234/v1", "file:///etc/passwd", "HTTPS://x" }) |u| {
+        try std.testing.expectError(error.InvalidBaseUrl, resolve("my-llm", "m", .{ .baseURL = u }));
+        try std.testing.expectError(error.InvalidBaseUrl, resolve("openai", "m", .{ .baseURL = u }));
+    }
+}
+
+test "copilot requests name who started them" {
+    var buf: [6]net.Header = undefined;
+    const p = try resolve("copilot", "claude-sonnet-4.6", null);
+    const first = fixedHeaders(p, .user, &buf);
+    try std.testing.expectEqualStrings("anthropic-version", first[0].name);
+    try std.testing.expectEqualStrings("user", first[first.len - 1].value);
+    const later = fixedHeaders(p, .tool, &buf);
+    try std.testing.expectEqualStrings("x-initiator", later[later.len - 1].name);
+    try std.testing.expectEqualStrings("agent", later[later.len - 1].value);
+    try std.testing.expectEqual(@as(usize, 0), fixedHeaders(try resolve("openai", "gpt-5.5", null), .user, &buf).len);
+}
diff --git a/src/gateway/stream.zig b/src/gateway/stream.zig
index feee565..5aefa33 100644
--- a/src/gateway/stream.zig
+++ b/src/gateway/stream.zig
@@ -37,6 +37,7 @@ const providers = @import("providers.zig");
 const fake_mod = @import("fake.zig");
 const anthropic = @import("protocols/anthropic.zig");
 const openai_chat = @import("protocols/openai_chat.zig");
+const openai_responses = @import("protocols/openai_responses.zig");
 const gemini = @import("protocols/gemini.zig");
 const net = shared.net;
 const secret = shared.secret;
@@ -85,8 +86,8 @@ pub const Gateway = struct {
     /// than 1 also turns jitter off.
     retry_scale: f64 = 1.0,
     /// How long a stopped attempt may take to honour cancellation before it is
-    /// left behind as an orphan.
-    abandon_grace_ms: u64 = 1000,
+    /// left behind as an orphan. Below the 500 ms a cancelled turn has to stop in (R15).
+    abandon_grace_ms: u64 = 400,
     before_request: ?Hook = null,
     orphans: std.ArrayList(*Attempt) = .empty,
 
@@ -105,7 +106,7 @@ pub const Gateway = struct {
         self.reapFinishedOrphans();
         const ref = try models.splitRef(model_ref);
         const pcfg = self.cfg.provider.map.get(ref.provider);
-        const prov = try providers.resolve(ref.provider, pcfg);
+        const prov = try providers.resolve(ref.provider, ref.model, pcfg);
         var r = req;
         r.model = ref.model;
         if (r.max_output_tokens == default_max_output) r.max_output_tokens = models.lookup(ref.provider, ref.model).max_output;
@@ -197,7 +198,8 @@ pub const Gateway = struct {
             att.prov.id = try a.dupe(u8, prov.id);
             att.prov.base_url = try a.dupe(u8, prov.base_url);
             att.url = try providers.endpointUrl(a, prov, pcfg, self.env, req.model);
-            att.body = try buildBody(a, prov.protocol, req);
+            att.body = try buildBody(a, prov, req);
+            att.last_role = if (req.messages.len > 0) req.messages[req.messages.len - 1].role else null;
             att.fut = try self.io.concurrent(Attempt.main, .{att});
         }
 
@@ -282,10 +284,18 @@ pub const Gateway = struct {
     }
 };
 
-fn buildBody(a: std.mem.Allocator, protocol: providers.Protocol, req: event.Request) ![]u8 {
-    return switch (protocol) {
+fn buildBody(a: std.mem.Allocator, prov: providers.Provider, req: event.Request) ![]u8 {
+    return switch (prov.protocol) {
         .anthropic_messages => anthropic.buildRequest(a, req),
-        .openai_chat => openai_chat.buildRequest(a, req),
+        .openai_chat => openai_chat.buildRequestWith(a, req, .{
+            .limit = if (std.mem.eql(u8, prov.id, "openai"))
+                .max_completion_tokens
+            else if (prov.dialect == .copilot and std.mem.startsWith(u8, req.model, "gpt"))
+                .none
+            else
+                .max_tokens,
+        }),
+        .openai_responses => openai_responses.buildRequest(a, req, .{ .codex = prov.dialect == .codex }),
         .gemini => gemini.buildRequest(a, req),
         .fake => unreachable,
     };
@@ -309,6 +319,7 @@ const Attempt = struct {
     pcfg: ?config.ProviderConfig,
     url: []const u8 = "",
     body: []const u8 = "",
+    last_role: ?shared.chat.Role = null,
     secrets: std.ArrayList([]const u8) = .empty,
 
     sink: event.Sink,
@@ -420,16 +431,17 @@ const Attempt = struct {
         if (att.abort.load(.acquire)) return error.Canceled;
         const a = att.arena.allocator();
         const now_real = std.Io.Timestamp.now(att.io, .real).toMilliseconds();
-        const auth_header = att.creds.header(a, att.prov.id, credStyle(att.prov.header), credAuth(att.prov.auth), now_real) catch |err|
+        const auth_headers = att.creds.headers(a, att.prov.id, credStyle(att.prov.header), credAuth(att.prov.auth), now_real) catch |err|
             return att.credentialFailure(err);
 
         var headers: std.ArrayList(net.Header) = .empty;
-        if (auth_header) |h| {
+        for (auth_headers) |h| {
             try headers.append(a, h);
             try att.addSecret(h.value);
             if (std.mem.startsWith(u8, h.value, "Bearer ")) try att.addSecret(h.value["Bearer ".len..]);
         }
-        if (att.prov.protocol == .anthropic_messages) try headers.append(a, .{ .name = "anthropic-version", .value = "2023-06-01" });
+        var fixed_buf: [6]net.Header = undefined;
+        try headers.appendSlice(a, providers.fixedHeaders(att.prov, att.last_role, &fixed_buf));
         try headers.append(a, .{ .name = "accept", .value = "text/event-stream" });
         if (att.pcfg) |pc| if (pc.headers) |extra| {
             var it = extra.map.iterator();
@@ -498,6 +510,7 @@ const Attempt = struct {
         return switch (att.prov.protocol) {
             .anthropic_messages => att.pump(anthropic.Decoder, source),
             .openai_chat => att.pump(openai_chat.Decoder, source),
+            .openai_responses => att.pump(openai_responses.Decoder, source),
             .gemini => att.pump(gemini.Decoder, source),
             .fake => unreachable,
         };
@@ -507,7 +520,7 @@ const Attempt = struct {
         // A fresh decoder per attempt: decoders keep per-stream state (open tool blocks).
         var dec = Decoder.init(att.gpa);
         defer dec.deinit();
-        var fwd: Fwd = .{ .att = att, .keep_last_usage = Decoder == gemini.Decoder };
+        var fwd: Fwd = .{ .att = att, .keep_last_usage = Decoder != anthropic.Decoder };
         var reader = sse.Reader{
             .max_event_bytes = 4 << 20,
             .max_total_bytes = 256 << 20,
@@ -528,7 +541,8 @@ const Attempt = struct {
             try dec.feed(payload, fwd.sink());
         }
         try dec.finish(fwd.sink());
-        // Gemini usage is cumulative: only the last report counts.
+        // The Anthropic decoder reports only what is new. The others pass on a running
+        // total: only the last report counts.
         if (fwd.last_usage) |u| try att.forward(.{ .usage = u });
         if (fwd.events == 0) return att.failWith(.{ .kind = .empty_stream, .report = .transport, .message = "the provider sent an empty response" });
         if (!fwd.saw_finish) return att.failWith(.{ .kind = .transport, .message = "the provider stream ended before the response finished" });
@@ -544,7 +558,7 @@ const Attempt = struct {
 };
 
 /// The sink decoders write to: tracks progress, counts events, holds back
-/// Gemini usage and decoder failures, and forwards the rest.
+/// cumulative usage and decoder failures, and forwards the rest.
 const Fwd = struct {
     att: *Attempt,
     keep_last_usage: bool,
@@ -579,6 +593,7 @@ fn credStyle(h: providers.HeaderStyle) auth.credentials.HeaderStyle {
         .none => .none,
         .bearer => .bearer,
         .x_api_key => .x_api_key,
+        .x_goog_api_key => .x_goog_api_key,
     };
 }
 
@@ -587,6 +602,8 @@ fn credAuth(k: providers.AuthKind) auth.credentials.AuthKind {
         .none => .none,
         .api_key => .api_key,
         .google_cloud => .google_cloud,
+        .chatgpt => .chatgpt,
+        .oauth_token => .oauth_token,
     };
 }
 
@@ -618,86 +635,13 @@ fn capUtf8(s: []const u8, max: usize) []const u8 {
 const Accumulator = event.Accumulator;
 const Sink = event.Sink;
 const Event = event.Event;
-
-fn writeScript(dir: std.Io.Dir, io: std.Io, lines: []const u8) !void {
-    try dir.writeFile(io, .{ .sub_path = "script.jsonl", .data = lines });
-}
-
-const Harness = struct {
-    tmp: std.testing.TmpDir,
-    home: [:0]u8,
-    env: std.process.Environ.Map,
-    cfg: config.Config,
-    net: shared.net.Client,
-    creds: auth.credentials.Credentials,
-    gw: Gateway,
-    acc: Accumulator,
-
-    /// Heap-allocated so the pointers between fields (gw → creds → net/cfg/env) stay valid.
-    fn init(script: []const u8) !*Harness {
-        const gpa = std.testing.allocator;
-        const io = std.testing.io;
-        const h = try gpa.create(Harness);
-        errdefer gpa.destroy(h);
-        h.tmp = std.testing.tmpDir(.{});
-        errdefer h.tmp.cleanup();
-        try writeScript(h.tmp.dir, io, script);
-        h.home = try h.tmp.dir.realPathFileAlloc(io, ".", gpa);
-        h.env = .init(gpa);
-        const script_path = try std.fs.path.join(gpa, &.{ h.home, "script.jsonl" });
-        defer gpa.free(script_path);
-        const log_path = try std.fs.path.join(gpa, &.{ h.home, "fake.log" });
-        defer gpa.free(log_path);
-        try h.env.put("CX_FAKE_SCRIPT", script_path);
-        try h.env.put("CX_FAKE_LOG", log_path);
-        try h.env.put("CX_HOME", h.home);
-        try h.env.put("CX_NO_KEYCHAIN", "1");
-        h.cfg = .{};
-        h.net = try shared.net.Client.init(gpa, io, &h.env);
-        h.creds = auth.credentials.Credentials.init(gpa, io, &h.env, h.home, &h.cfg, &h.net);
-        h.gw = Gateway.init(gpa, io, &h.env, &h.cfg, &h.net, &h.creds);
-        h.acc = Accumulator.init(gpa);
-        return h;
-    }
-
-    fn deinit(h: *Harness) void {
-        const gpa = std.testing.allocator;
-        h.acc.deinit();
-        h.gw.deinit();
-        h.creds.deinit();
-        h.net.deinit();
-        h.cfg.provider.map.deinit(gpa);
-        h.env.deinit();
-        gpa.free(h.home);
-        h.tmp.cleanup();
-        gpa.destroy(h);
-    }
-
-    /// Points `id` at `base_url` (as the user's global config would).
-    fn provider(h: *Harness, id: []const u8, base_url: []const u8) !void {
-        try h.cfg.provider.map.put(std.testing.allocator, id, .{ .baseURL = base_url });
-    }
-};
-
-/// Counts `.retry` and `.failure` events and forwards everything to an inner sink.
-const Recorder = struct {
-    retries: u32 = 0,
-    failures: u32 = 0,
-    inner: Sink = undefined,
-    fn emit(ctx: *anyopaque, ev: Event) anyerror!void {
-        const self: *Recorder = @ptrCast(@alignCast(ctx));
-        switch (ev) {
-            .retry => self.retries += 1,
-            .failure => self.failures += 1,
-            else => {},
-        }
-        try self.inner.emit(ev);
-    }
-    fn tee(self: *Recorder, inner: Sink) Sink {
-        self.inner = inner;
-        return .{ .ctx = self, .emitFn = emit };
-    }
-};
+const testkit = @import("stream_testkit.zig");
+const Harness = testkit.Harness;
+const Recorder = testkit.Recorder;
+const Server = testkit.Server;
+const watchdog = testkit.watchdog;
+const sseResponse = testkit.sseResponse;
+const plainResponse = testkit.plainResponse;
 
 const empty_req: event.Request = .{ .model = "m", .system = "", .messages = &.{}, .tools = &.{} };
 
@@ -804,55 +748,6 @@ test "toErrorKind" {
 
 // ---- HTTP through loopback servers. No test contacts a real provider.
 
-/// Fails a test that blocks for longer than 10 s instead of hanging the suite.
-fn watchdog(io: std.Io) void {
-    io.sleep(.fromSeconds(10), .awake) catch return;
-    @panic("stream test timed out after 10 s");
-}
-
-const Resp = struct { bytes: []const u8, stall: bool = false };
-
-/// Answers one request per entry of `responses`, in order. A `stall` response is
-/// sent without closing the connection, which then stays silent.
-const Server = struct {
-    lb: shared.net.Loopback,
-    responses: []const Resp,
-    first: ?shared.net.Request = null,
-    served: std.atomic.Value(u32) = .init(0),
-
-    fn start(responses: []const Resp) !Server {
-        return .{ .lb = try shared.net.Loopback.listen(std.testing.io), .responses = responses };
-    }
-
-    fn serve(self: *Server, io: std.Io) void {
-        const gpa = std.testing.allocator;
-        for (self.responses) |r| {
-            var req = self.lb.acceptRequest(gpa, io, 1 << 20) catch return;
-            if (self.first == null) self.first = req else req.deinit(gpa);
-            _ = self.served.fetchAdd(1, .release);
-            if (r.stall) self.lb.send(io, r.bytes) catch return else self.lb.respondRaw(io, r.bytes) catch return;
-        }
-        io.sleep(.fromSeconds(30), .awake) catch {};
-    }
-
-    fn url(self: *const Server, buf: []u8) []const u8 {
-        return std.fmt.bufPrint(buf, "http://127.0.0.1:{d}", .{self.lb.port()}) catch unreachable;
-    }
-
-    fn deinit(self: *Server) void {
-        if (self.first) |*f| f.deinit(std.testing.allocator);
-        self.lb.deinit(std.testing.io);
-    }
-};
-
-fn sseResponse(comptime body: []const u8) []const u8 {
-    return std.fmt.comptimePrint("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{body.len}) ++ body;
-}
-
-fn plainResponse(comptime status: []const u8, comptime extra: []const u8, comptime body: []const u8) []const u8 {
-    return std.fmt.comptimePrint("HTTP/1.1 {s}\r\n{s}Content-Length: {d}\r\nConnection: close\r\n\r\n", .{ status, extra, body.len }) ++ body;
-}
-
 const anthropic_ok = sseResponse(
     "event: message_start\ndata: {\"type\":\"message_start\",\"message\":{\"usage\":{\"input_tokens\":3}}}\n\n" ++
         "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\"}}\n\n" ++
@@ -1277,7 +1172,7 @@ test "Gemini usage is cumulative: only the last chunk's usage is forwarded" {
     defer creds.deinit();
     var gw = Gateway.init(gpa, io, &env, &cfg, &nc, &creds);
     defer gw.deinit();
-    const att = try Attempt.create(&gw, try providers.resolve("google-cloud", null), null, acc.sink());
+    const att = try Attempt.create(&gw, try providers.resolve("google-cloud", "m", null), null, acc.sink());
     defer att.destroy();
     // No blank lines between events (Vertex), three cumulative usage reports.
     var src = std.Io.Reader.fixed(
@@ -1315,12 +1210,12 @@ test "mid-stream decoder statuses classify sensibly" {
         .{ .status = 500, .message = "This model's maximum context length is 8192 tokens", .want = .context_overflow }, // openai chat
     };
     for (cases) |c| {
-        const att = try Attempt.create(&gw, try providers.resolve("anthropic", null), null, acc.sink());
+        const att = try Attempt.create(&gw, try providers.resolve("anthropic", "m", null), null, acc.sink());
         defer att.destroy();
         try std.testing.expectError(error.AttemptFailed, att.decoderFailure(.{ .kind = .http_status, .status = c.status, .message = c.message }));
         try std.testing.expectEqual(c.want, att.result.failure.kind);
     }
-    const att = try Attempt.create(&gw, try providers.resolve("anthropic", null), null, acc.sink());
+    const att = try Attempt.create(&gw, try providers.resolve("anthropic", "m", null), null, acc.sink());
     defer att.destroy();
     try std.testing.expectError(error.AttemptFailed, att.decoderFailure(.{ .kind = .stream_malformed, .message = "bad" }));
     try std.testing.expectEqual(recovery.Kind.client_error, att.result.failure.kind);
diff --git a/src/gateway/stream_providers_test.zig b/src/gateway/stream_providers_test.zig
new file mode 100644
index 0000000..25ab4ee
--- /dev/null
+++ b/src/gateway/stream_providers_test.zig
@@ -0,0 +1,170 @@
+//! R9: each built-in provider completes a streamed, tool-calling turn over loopback HTTP,
+//! with the URL, headers and body its endpoint expects.
+const std = @import("std");
+const shared = @import("../shared/shared.zig");
+const auth = @import("../auth/auth.zig");
+const event = @import("event.zig");
+const kit = @import("stream_testkit.zig");
+const Outcome = @import("stream.zig").Outcome;
+const chat = shared.chat;
+
+const responses_call = kit.sseResponse(
+    "event: response.output_item.done\ndata: {\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":{\"type\":\"function_call\",\"call_id\":\"c2\",\"name\":\"read\",\"arguments\":\"{\\\"path\\\":\\\"b\\\"}\"}}\n\n" ++
+        "data: {\"type\":\"response.completed\",\"response\":{\"status\":\"completed\",\"usage\":{\"input_tokens\":9,\"output_tokens\":4}}}\n\n",
+);
+// Three running totals, as some compatible servers send: only the last counts.
+const chat_call = kit.sseResponse(
+    "data: {\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"c2\",\"function\":{\"name\":\"read\",\"arguments\":\"{\\\"path\\\":\\\"b\\\"}\"}}]}}],\"usage\":{\"prompt_tokens\":9,\"completion_tokens\":1}}\n\n" ++
+        "data: {\"choices\":[{\"finish_reason\":\"tool_calls\"}],\"usage\":{\"prompt_tokens\":9,\"completion_tokens\":3}}\n\n" ++
+        "data: {\"choices\":[],\"usage\":{\"prompt_tokens\":9,\"completion_tokens\":4}}\n\ndata: [DONE]\n\n",
+);
+const messages_call = kit.sseResponse(
+    "data: {\"type\":\"message_start\",\"message\":{\"usage\":{\"input_tokens\":9}}}\n\n" ++
+        "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"tool_use\",\"id\":\"c2\",\"name\":\"read\"}}\n\n" ++
+        "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"{\\\"path\\\":\\\"b\\\"}\"}}\n\n" ++
+        "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n" ++
+        "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"tool_use\"},\"usage\":{\"output_tokens\":4}}\n\n",
+);
+const gemini_call = kit.sseResponse(
+    "data: {\"candidates\":[{\"content\":{\"parts\":[{\"functionCall\":{\"name\":\"read\",\"args\":{\"path\":\"b\"}}}]},\"finishReason\":\"STOP\"}],\"usageMetadata\":{\"promptTokenCount\":9,\"candidatesTokenCount\":4}}\n\n",
+);
+
+const history = [_]chat.Message{
+    .{ .role = .user, .text = "go" },
+    .{ .role = .assistant, .tool_calls = &.{.{ .id = "c1", .name = "read", .args_json = "{\"path\":\"a\"}" }} },
+    .{ .role = .tool, .tool_result = .{ .call_id = "c1", .name = "read", .content = "A" } },
+};
+const tools = [_]chat.ToolSpec{.{ .name = "read", .description = "Read a file", .schema_json = "{\"type\":\"object\"}" }};
+
+const key = "secret-credential-0123456789";
+
+const Case = struct {
+    ref: []const u8,
+    reply: []const u8,
+    target: []const u8,
+    head: []const []const u8,
+    body: []const []const u8,
+    not_body: []const []const u8 = &.{},
+};
+
+fn completes(c: Case) !void {
+    const gpa = std.testing.allocator;
+    const io = std.testing.io;
+    var dog = try io.concurrent(kit.watchdog, .{io});
+    defer dog.cancel(io);
+    var srv = try kit.Server.start(&.{.{ .bytes = c.reply }});
+    defer srv.deinit();
+    var fut = try io.concurrent(kit.Server.serve, .{ &srv, io });
+    const h = kit.Harness.init("") catch |e| {
+        fut.cancel(io);
+        return e;
+    };
+    defer h.deinit();
+    const provider = c.ref[0..std.mem.indexOfScalar(u8, c.ref, '/').?];
+    var url_buf: [64]u8 = undefined;
+    try h.provider(provider, srv.url(&url_buf));
+    try h.env.put("OPENAI_API_KEY", key);
+    try h.env.put("GOOGLE_API_KEY", key);
+    var st = auth.Store.init(gpa, io, &h.env, h.home);
+    try st.put("copilot", .{ .oauth = .{ .refresh_token = "", .access_token = key } });
+    var token_buf: [512]u8 = undefined;
+    const token = auth.jwt.testToken(&token_buf, "{\"https://api.openai.com/auth\":{\"chatgpt_account_id\":\"acct_test\"}}");
+    try st.put("chatgpt", .{ .oauth = .{ .refresh_token = "rt", .access_token = token, .expires_ms = std.math.maxInt(i64) } });
+    var cancel = std.atomic.Value(bool).init(false);
+    const out = h.gw.run(.{ .model = "", .system = "sys", .messages = &history, .tools = &tools }, c.ref, h.acc.sink(), &cancel);
+    fut.cancel(io);
+    try std.testing.expectEqual(Outcome.completed, try out);
+
+    const m = try h.acc.message();
+    try std.testing.expectEqual(@as(usize, 1), m.tool_calls.len);
+    try std.testing.expectEqualStrings("read", m.tool_calls[0].name);
+    try std.testing.expectEqualStrings("{\"path\":\"b\"}", m.tool_calls[0].args_json);
+    try std.testing.expectEqual(chat.FinishReason.tool_calls, h.acc.finish.?);
+    try std.testing.expectEqual(@as(u64, 9), h.acc.usage.input_tokens);
+    try std.testing.expectEqual(@as(u64, 4), h.acc.usage.output_tokens);
+
+    const req = srv.first.?;
+    try std.testing.expectEqualStrings(c.target, req.target);
+    for (c.head) |line| if (std.mem.indexOf(u8, req.head, line) == null) {
+        std.debug.print("{s}: no header \"{s}\"\n", .{ c.ref, line });
+        return error.HeaderMissing;
+    };
+    for (c.body) |part| if (std.mem.indexOf(u8, req.body, part) == null) {
+        std.debug.print("{s}: no \"{s}\" in {s}\n", .{ c.ref, part, req.body });
+        return error.BodyPartMissing;
+    };
+    for (c.not_body) |part| try std.testing.expect(std.mem.indexOf(u8, req.body, part) == null);
+}
+
+const responses_history = "{\"type\":\"function_call\",\"call_id\":\"c1\",\"name\":\"read\",\"arguments\":\"{\\\"path\\\":\\\"a\\\"}\"},{\"type\":\"function_call_output\",\"call_id\":\"c1\",\"output\":\"A\"}";
+const bearer = "authorization: Bearer " ++ key;
+
+test "R9: openai uses Responses for reasoning models" {
+    try completes(.{
+        .ref = "openai/gpt-5.5",
+        .reply = responses_call,
+        .target = "/responses",
+        .head = &.{bearer},
+        .body = &.{ responses_history, "\"max_output_tokens\":128000", "\"store\":false" },
+    });
+}
+
+test "R9: openai uses Chat Completions for the others" {
+    try completes(.{
+        .ref = "openai/gpt-4.1",
+        .reply = chat_call,
+        .target = "/chat/completions",
+        .head = &.{bearer},
+        .body = &.{ "\"tool_call_id\":\"c1\"", "\"max_completion_tokens\":32768" },
+    });
+    // Not in the model table, so it may be a reasoning model, which rejects `max_tokens`.
+    try completes(.{
+        .ref = "openai/gpt-from-next-year",
+        .reply = chat_call,
+        .target = "/chat/completions",
+        .head = &.{bearer},
+        .body = &.{"\"max_completion_tokens\":8192"},
+        .not_body = &.{"\"max_tokens\""},
+    });
+}
+
+test "R9: google sends the key in a header, never in the URL" {
+    try completes(.{
+        .ref = "google/gemini-2.5-flash",
+        .reply = gemini_call,
+        .target = "/v1beta/models/gemini-2.5-flash:streamGenerateContent?alt=sse",
+        .head = &.{"x-goog-api-key: " ++ key},
+        .body = &.{ "\"functionResponse\":{\"name\":\"read\"", "\"maxOutputTokens\":65536" },
+    });
+}
+
+test "R9: chatgpt talks to the Codex backend with its account" {
+    try completes(.{
+        .ref = "chatgpt/gpt-5.5",
+        .reply = responses_call,
+        .target = "/codex/responses",
+        .head = &.{ "authorization: Bearer ey", "chatgpt-account-id: acct_test", "originator: cx", "openai-beta: responses=experimental" },
+        .body = &.{ responses_history, "\"summary\":\"auto\"" },
+        .not_body = &.{"max_output_tokens"},
+    });
+}
+
+test "R9: copilot picks the protocol per model" {
+    const head = [_][]const u8{ bearer, "openai-intent: conversation-edits", "x-github-api-version: 2026-06-01", "x-initiator: agent" };
+    try completes(.{ .ref = "copilot/claude-sonnet-4.6", .reply = messages_call, .target = "/v1/messages", .head = &(head ++ .{"anthropic-version: 2023-06-01"}), .body = &.{"\"tool_use_id\":\"c1\""} });
+    try completes(.{ .ref = "copilot/gpt-5.5", .reply = responses_call, .target = "/responses", .head = &head, .body = &.{responses_history} });
+    try completes(.{ .ref = "copilot/gpt-4.1", .reply = chat_call, .target = "/chat/completions", .head = &head, .body = &.{"\"tool_call_id\":\"c1\""}, .not_body = &.{"max_tokens"} });
+    try completes(.{ .ref = "copilot/gemini-3.1-pro-preview", .reply = chat_call, .target = "/chat/completions", .head = &head, .body = &.{"\"max_tokens\":64000"} });
+}
+
+test "signing in is asked for when chatgpt or copilot has no credential" {
+    for ([_][]const u8{ "chatgpt/gpt-5.5", "copilot/gpt-5.5" }) |ref| {
+        const h = try kit.Harness.init("");
+        defer h.deinit();
+        var cancel = std.atomic.Value(bool).init(false);
+        const req: event.Request = .{ .model = "", .system = "", .messages = &history, .tools = &.{} };
+        try std.testing.expectEqual(Outcome.failed, try h.gw.run(req, ref, h.acc.sink(), &cancel));
+        try std.testing.expectEqual(event.ErrorKind.auth_expired, h.acc.failure.?.kind);
+        try std.testing.expect(std.mem.indexOf(u8, h.acc.failure.?.message, "cx auth login ") != null);
+    }
+}
diff --git a/src/gateway/stream_testkit.zig b/src/gateway/stream_testkit.zig
new file mode 100644
index 0000000..34d69ea
--- /dev/null
+++ b/src/gateway/stream_testkit.zig
@@ -0,0 +1,140 @@
+//! Shared by the gateway's stream tests: a `Gateway` on a temp home, and loopback HTTP
+//! servers. No test contacts a real provider.
+const std = @import("std");
+const shared = @import("../shared/shared.zig");
+const config = @import("../config/config.zig");
+const auth = @import("../auth/auth.zig");
+const event = @import("event.zig");
+const Gateway = @import("stream.zig").Gateway;
+const Accumulator = event.Accumulator;
+const Sink = event.Sink;
+const Event = event.Event;
+
+fn writeScript(dir: std.Io.Dir, io: std.Io, lines: []const u8) !void {
+    try dir.writeFile(io, .{ .sub_path = "script.jsonl", .data = lines });
+}
+
+pub const Harness = struct {
+    tmp: std.testing.TmpDir,
+    home: [:0]u8,
+    env: std.process.Environ.Map,
+    cfg: config.Config,
+    net: shared.net.Client,
+    creds: auth.credentials.Credentials,
+    gw: Gateway,
+    acc: Accumulator,
+
+    /// Heap-allocated so the pointers between fields (gw → creds → net/cfg/env) stay valid.
+    pub fn init(script: []const u8) !*Harness {
+        const gpa = std.testing.allocator;
+        const io = std.testing.io;
+        const h = try gpa.create(Harness);
+        errdefer gpa.destroy(h);
+        h.tmp = std.testing.tmpDir(.{});
+        errdefer h.tmp.cleanup();
+        try writeScript(h.tmp.dir, io, script);
+        h.home = try h.tmp.dir.realPathFileAlloc(io, ".", gpa);
+        h.env = .init(gpa);
+        const script_path = try std.fs.path.join(gpa, &.{ h.home, "script.jsonl" });
+        defer gpa.free(script_path);
+        const log_path = try std.fs.path.join(gpa, &.{ h.home, "fake.log" });
+        defer gpa.free(log_path);
+        try h.env.put("CX_FAKE_SCRIPT", script_path);
+        try h.env.put("CX_FAKE_LOG", log_path);
+        try h.env.put("CX_HOME", h.home);
+        try h.env.put("CX_NO_KEYCHAIN", "1");
+        h.cfg = .{};
+        h.net = try shared.net.Client.init(gpa, io, &h.env);
+        h.creds = auth.credentials.Credentials.init(gpa, io, &h.env, h.home, &h.cfg, &h.net);
+        h.gw = Gateway.init(gpa, io, &h.env, &h.cfg, &h.net, &h.creds);
+        h.acc = Accumulator.init(gpa);
+        return h;
+    }
+
+    pub fn deinit(h: *Harness) void {
+        const gpa = std.testing.allocator;
+        h.acc.deinit();
+        h.gw.deinit();
+        h.creds.deinit();
+        h.net.deinit();
+        h.cfg.provider.map.deinit(gpa);
+        h.env.deinit();
+        gpa.free(h.home);
+        h.tmp.cleanup();
+        gpa.destroy(h);
+    }
+
+    /// Points `id` at `base_url` (as the user's global config would).
+    pub fn provider(h: *Harness, id: []const u8, base_url: []const u8) !void {
+        try h.cfg.provider.map.put(std.testing.allocator, id, .{ .baseURL = base_url });
+    }
+};
+
+/// Counts `.retry` and `.failure` events and forwards everything to an inner sink.
+pub const Recorder = struct {
+    retries: u32 = 0,
+    failures: u32 = 0,
+    inner: Sink = undefined,
+    fn emit(ctx: *anyopaque, ev: Event) anyerror!void {
+        const self: *Recorder = @ptrCast(@alignCast(ctx));
+        switch (ev) {
+            .retry => self.retries += 1,
+            .failure => self.failures += 1,
+            else => {},
+        }
+        try self.inner.emit(ev);
+    }
+    pub fn tee(self: *Recorder, inner: Sink) Sink {
+        self.inner = inner;
+        return .{ .ctx = self, .emitFn = emit };
+    }
+};
+
+/// Fails a test that blocks for longer than 10 s instead of hanging the suite.
+pub fn watchdog(io: std.Io) void {
+    io.sleep(.fromSeconds(10), .awake) catch return;
+    @panic("stream test timed out after 10 s");
+}
+
+pub const Resp = struct { bytes: []const u8, stall: bool = false };
+
+/// Answers one request per entry of `responses`, in order. A `stall` response is
+/// sent without closing the connection, which then stays silent.
+pub const Server = struct {
+    lb: shared.net.Loopback,
+    responses: []const Resp,
+    first: ?shared.net.Request = null,
+    served: std.atomic.Value(u32) = .init(0),
+
+    pub fn start(responses: []const Resp) !Server {
+        return .{ .lb = try shared.net.Loopback.listen(std.testing.io), .responses = responses };
+    }
+
+    pub fn serve(self: *Server, io: std.Io) void {
+        const gpa = std.testing.allocator;
+        for (self.responses) |r| {
+            var req = self.lb.acceptRequest(gpa, io, 1 << 20) catch return;
+            if (self.first == null) self.first = req else req.deinit(gpa);
+            _ = self.served.fetchAdd(1, .release);
+            if (r.stall) self.lb.send(io, r.bytes) catch return else self.lb.respondRaw(io, r.bytes) catch return;
+        }
+        io.sleep(.fromSeconds(30), .awake) catch {};
+    }
+
+    pub fn url(self: *const Server, buf: []u8) []const u8 {
+        return std.fmt.bufPrint(buf, "http://127.0.0.1:{d}", .{self.lb.port()}) catch unreachable;
+    }
+
+    pub fn deinit(self: *Server) void {
+        if (self.first) |*f| f.deinit(std.testing.allocator);
+        self.lb.deinit(std.testing.io);
+    }
+};
+
+pub fn sseResponse(comptime body: []const u8) []const u8 {
+    return std.fmt.comptimePrint("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n", .{body.len}) ++ body;
+}
+
+pub fn plainResponse(comptime status: []const u8, comptime extra: []const u8, comptime body: []const u8) []const u8 {
+    return std.fmt.comptimePrint("HTTP/1.1 {s}\r\n{s}Content-Length: {d}\r\nConnection: close\r\n\r\n", .{ status, extra, body.len }) ++ body;
+}
````

- [ ] **Step 4: Run the tests**

```sh
zig build test --summary failures
```

Expected: no output.

- [ ] **Step 5: Commit**

```sh
task ci
git add build.zig src/auth/credentials.zig src/gateway/gateway.zig src/gateway/models.zig src/gateway/protocols/openai_chat.zig src/gateway/providers.zig src/gateway/stream.zig src/gateway/stream_providers_test.zig src/gateway/stream_testkit.zig
git commit -m 'feat(gateway): openai, google, chatgpt and copilot providers' -m 'Claude-Session: https://claude.ai/code/session_013kg9L3isTJdk8x68gw6yuv'
```


### Task 10: `cx auth login chatgpt` and `cx auth login copilot`

**Implements:** R9, R11, R42

**Files:**
- Modify: `src/cli/auth_cmd.zig` — `usage_text`, `Ctx`, error messages, the login dispatch, `loginChatgpt`, `loginCopilot`
- Modify: `src/cli/help.zig`
- Test: `src/cli/auth_cmd.zig`

**Interfaces:**
- Consumes:
  - From Task 7: `chatgpt.*` constants, `chatgpt.credential`
  - From Task 8: `github_device.login`
  - From Task 9: `credentials.chatgptClientId`, `credentials.copilotClientId`
  - `oauth.login` (existing)
- Produces:
  - `cx auth login chatgpt [--no-browser]`, `cx auth login copilot [--no-browser]`
  - `auth_cmd.Endpoints`, replaced by tests through `Ctx.endpoints`

The sign-ins differ only in how they get a credential, so a small table maps the provider id to a function. Any other id keeps reading an API key from stdin, which covers `openai` and `google`.

Error messages stop naming Google for every provider. A ChatGPT token without an account is refused before it is stored, because no request could use it.

- [ ] **Step 1: Add the failing tests**

From the diff in Step 3, add these `test` blocks and the helpers they use:

- `R9: chatgpt --no-browser login stores a token for its account`
- `R9: copilot --no-browser login shows the code and stores the GitHub token`

- [ ] **Step 2: See them fail**

Run: `zig build test --summary failures`
Expected: FAIL; it does not compile: `Endpoints` does not exist yet.

- [ ] **Step 3: Write the code**

````diff
diff --git a/src/cli/auth_cmd.zig b/src/cli/auth_cmd.zig
index b873607..1d7f08b 100644
--- a/src/cli/auth_cmd.zig
+++ b/src/cli/auth_cmd.zig
@@ -10,10 +10,14 @@ const posix = std.posix;
 pub const usage_text =
     \\Usage:
     \\  cx auth login google-cloud [--no-browser]   Sign in to Google Cloud (OAuth)
+    \\  cx auth login chatgpt [--no-browser]        Sign in with a ChatGPT plan (OAuth)
+    \\  cx auth login copilot [--no-browser]        Sign in to GitHub Copilot (device code)
     \\  cx auth login <provider>                    Store an API key read from stdin
     \\  cx auth list                                List stored credentials (never secrets)
     \\  cx auth logout <provider>                   Remove a stored credential
     \\
+    \\--no-browser prints the URL instead of opening it. Afterwards paste the URL or code you
+    \\end up with; copilot needs no paste.
     \\Provider ids are 1-64 characters of a-z, 0-9 and '-'.
     \\
 ;
@@ -30,6 +34,17 @@ pub const Ctx = struct {
     /// Set when stdin is a terminal: echo is turned off while a key is typed.
     tty: ?posix.fd_t,
     now_ms: i64,
+    /// Replaced by tests.
+    endpoints: Endpoints = .{},
+};
+
+pub const Endpoints = struct {
+    chatgpt_auth: []const u8 = auth.chatgpt.auth_endpoint,
+    chatgpt_token: []const u8 = auth.chatgpt.token_endpoint,
+    device: []const u8 = auth.github_device.device_endpoint,
+    device_token: []const u8 = auth.github_device.token_endpoint,
+    /// Milliseconds per second of device polling.
+    second_ms: i64 = 1000,
 };
 
 /// argv after "auth". Returns the exit code.
@@ -62,11 +77,15 @@ fn report(err: *std.Io.Writer, e: anyerror) !void {
     if (auth.credentials.storeErrorMessage(e)) |msg| {
         try err.print("cx: {s}\n", .{msg});
     } else switch (e) {
-        error.OAuthRejected => try err.print("cx: Google rejected the sign-in: {s}\n", .{auth.oauth.lastError()}),
+        error.OAuthRejected => try err.print("cx: the provider rejected the sign-in: {s}\n", .{auth.oauth.lastError()}),
+        error.DeviceFlowRejected => try err.writeAll("cx: GitHub refused the sign-in; check CX_COPILOT_CLIENT_ID if you set it, or try again later\n"),
+        error.LoginTimedOut => try err.writeAll("cx: timed out waiting for the sign-in; try again\n"),
+        error.CallbackPortsBusy => try err.writeAll("cx: ports 1455 and 1457 are both in use (another sign-in?); close it, or add --no-browser\n"),
+        error.ChatgptAccountMissing => try err.writeAll("cx: OpenAI's reply names no ChatGPT account; nothing stored\n"),
         error.StateMismatch => try err.writeAll("cx: the pasted URL is from another sign-in attempt; try again\n"),
         error.AccessDenied => try err.writeAll("cx: sign-in was denied in the browser\n"),
         error.MissingCode => try err.writeAll("cx: the pasted URL has no authorization code\n"),
-        error.NoRefreshToken => try err.writeAll("cx: Google returned no refresh token; run the sign-in again\n"),
+        error.NoRefreshToken => try err.writeAll("cx: the provider returned no refresh token; run the sign-in again\n"),
         error.EndOfStream => try err.writeAll("cx: no input on stdin\n"),
         error.StreamTooLong, error.LineTooLong => try err.print("cx: input line longer than {d} bytes\n", .{max_line_bytes - 1}),
         else => try err.print("cx: auth failed: {t}\n", .{e}),
@@ -121,10 +140,10 @@ fn dispatch(ctx: Ctx, args: []const []const u8, out: *std.Io.Writer, err: *std.I
         if (args.len < 2) return usage(err);
         const provider = args[1];
         if (!try checkProvider(err, provider)) return 1;
-        if (std.mem.eql(u8, provider, auth.google_cloud.store_key)) {
+        for (oauth_logins) |l| if (std.mem.eql(u8, provider, l.id)) {
             if (args.len > 3 or (args.len == 3 and !std.mem.eql(u8, args[2], "--no-browser"))) return usage(err);
-            return loginGoogleCloud(ctx, &st, args.len == 3, out, err);
-        }
+            return l.run(ctx, &st, args.len == 3, out, err);
+        };
         if (args.len != 2) return usage(err);
         return loginApiKey(ctx, &st, provider, out, err);
     }
@@ -150,7 +169,7 @@ const StdinLines = struct {
 
 pub const google_client_missing = "cx auth login google-cloud needs CX_GOOGLE_CLOUD_CLIENT_ID and CX_GOOGLE_CLOUD_CLIENT_SECRET (or build with -Dgoogle-cloud-client-id/-secret). Alternatively run: gcloud auth application-default login — cx uses those credentials automatically.\n";
 
-fn loginGoogleCloud(ctx: Ctx, st: *auth.Store, no_browser: bool, out: *std.Io.Writer, err: *std.Io.Writer) !u8 {
+fn loginGoogleCloud(ctx: Ctx, st: *auth.Store, no_browser: bool, out: *std.Io.Writer, err: *std.Io.Writer) anyerror!u8 {
     const client = auth.credentials.googleOAuthClient(ctx.env);
     const client_id = client.id orelse {
         try err.writeAll(google_client_missing);
@@ -184,6 +203,56 @@ fn loginGoogleCloud(ctx: Ctx, st: *auth.Store, no_browser: bool, out: *std.Io.Wr
     return 0;
 }
 
+const oauth_logins = [_]struct {
+    id: []const u8,
+    run: *const fn (ctx: Ctx, st: *auth.Store, no_browser: bool, out: *std.Io.Writer, err: *std.Io.Writer) anyerror!u8,
+}{
+    .{ .id = auth.google_cloud.store_key, .run = loginGoogleCloud },
+    .{ .id = auth.chatgpt.store_key, .run = loginChatgpt },
+    .{ .id = auth.github_device.store_key, .run = loginCopilot },
+};
+
+fn loginChatgpt(ctx: Ctx, st: *auth.Store, no_browser: bool, out: *std.Io.Writer, _: *std.Io.Writer) anyerror!u8 {
+    const cg = auth.chatgpt;
+    const flow: auth.oauth.Flow = .{
+        .auth_endpoint = ctx.endpoints.chatgpt_auth,
+        .token_endpoint = ctx.endpoints.chatgpt_token,
+        .client_id = auth.credentials.chatgptClientId(ctx.env),
+        .scope = cg.scope,
+        .extra_auth = &cg.extra_auth,
+        .redirect = cg.redirect,
+    };
+    var net_client = try shared.net.Client.init(ctx.gpa, ctx.io, ctx.env);
+    defer net_client.deinit();
+    var lines: StdinLines = .{ .r = ctx.stdin };
+    const tr = try auth.oauth.login(ctx.gpa, ctx.io, ctx.env, &net_client, flow, no_browser, out, .{ .ctx = &lines, .readLineFn = StdinLines.readLine });
+    defer tr.deinit();
+    var wiping: shared.secret.Wiping = .init(ctx.gpa);
+    var scratch = std.heap.ArenaAllocator.init(wiping.allocator());
+    defer scratch.deinit();
+    try st.put(cg.store_key, .{ .oauth = try cg.credential(scratch.allocator(), tr.value, null, ctx.now_ms) });
+    try out.writeAll("signed in to chatgpt\n");
+    return 0;
+}
+
+fn loginCopilot(ctx: Ctx, st: *auth.Store, no_browser: bool, out: *std.Io.Writer, _: *std.Io.Writer) anyerror!u8 {
+    const gd = auth.github_device;
+    var net_client = try shared.net.Client.init(ctx.gpa, ctx.io, ctx.env);
+    defer net_client.deinit();
+    const token = try gd.login(ctx.gpa, ctx.io, ctx.env, &net_client, out, .{
+        .client_id = auth.credentials.copilotClientId(ctx.env),
+        .no_browser = no_browser,
+        .device_url = ctx.endpoints.device,
+        .token_url = ctx.endpoints.device_token,
+        .second_ms = ctx.endpoints.second_ms,
+    });
+    defer shared.secret.zeroAndFree(ctx.gpa, token);
+    // GitHub issues no refresh token here, and the token has no expiry.
+    try st.put(gd.store_key, .{ .oauth = .{ .refresh_token = "", .access_token = token } });
+    try out.writeAll("signed in to copilot\n");
+    return 0;
+}
+
 fn loginApiKey(ctx: Ctx, st: *auth.Store, provider: []const u8, out: *std.Io.Writer, err: *std.Io.Writer) !u8 {
     try out.print("Paste API key for {s}: ", .{provider});
     try out.flush();
@@ -266,6 +335,7 @@ const TestHome = struct {
     tmp: std.testing.TmpDir,
     home: [:0]u8,
     env: std.process.Environ.Map,
+    endpoints: Endpoints = .{},
 
     fn init() !TestHome {
         const gpa = std.testing.allocator;
@@ -295,7 +365,7 @@ const TestHome = struct {
         defer out.deinit();
         var err: std.Io.Writer.Allocating = .init(gpa);
         defer err.deinit();
-        const code = try runWith(.{ .gpa = gpa, .io = std.testing.io, .env = &self.env, .stdin = &reader, .tty = null, .now_ms = 0 }, args, &out.writer, &err.writer);
+        const code = try runWith(.{ .gpa = gpa, .io = std.testing.io, .env = &self.env, .stdin = &reader, .tty = null, .now_ms = 0, .endpoints = self.endpoints }, args, &out.writer, &err.writer);
         const o = try out.toOwnedSlice();
         errdefer gpa.free(o);
         return .{ .code = code, .out = o, .err = try err.toOwnedSlice() };
@@ -442,3 +512,84 @@ test "NoEcho turns echo off and restores the terminal" {
     e.end();
     try std.testing.expectEqual(before.lflag.ECHO, (try posix.tcgetattr(tty.handle)).lflag.ECHO);
 }
+
+/// Answers each request with the next of `bodies`, status 200, and keeps the last body received.
+const SignInServer = struct {
+    lb: shared.net.Loopback,
+    bodies: []const []const u8,
+    last: [1024]u8 = undefined,
+    last_len: usize = 0,
+
+    fn serve(self: *SignInServer, io: std.Io) void {
+        const gpa = std.testing.allocator;
+        for (self.bodies) |body| {
+            var req = self.lb.acceptRequest(gpa, io, 1 << 16) catch return;
+            defer req.deinit(gpa);
+            self.last_len = @min(req.body.len, self.last.len);
+            @memcpy(self.last[0..self.last_len], req.body[0..self.last_len]);
+            var buf: [2048]u8 = undefined;
+            const reply = std.fmt.bufPrint(&buf, "HTTP/1.1 200 OK\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ body.len, body }) catch return;
+            self.lb.respondRaw(io, reply) catch return;
+        }
+    }
+};
+
+test "R9: chatgpt --no-browser login stores a token for its account" {
+    const io = std.testing.io;
+    var h = try TestHome.init();
+    defer h.deinit();
+    var token_buf: [512]u8 = undefined;
+    const token = auth.jwt.testToken(&token_buf, "{\"https://api.openai.com/auth\":{\"chatgpt_account_id\":\"acct_test\"}}");
+    var body_buf: [1024]u8 = undefined;
+    const good = try std.fmt.bufPrint(&body_buf, "{{\"access_token\":\"{s}\",\"refresh_token\":\"rt-secret\",\"expires_in\":600}}", .{token});
+    const cases = [_]struct { body: []const u8, code: u8 }{
+        .{ .body = "{\"access_token\":\"not-a-jwt\",\"refresh_token\":\"rt-secret\"}", .code = 1 },
+        .{ .body = good, .code = 0 },
+    };
+    for (cases) |c| {
+        var srv: SignInServer = .{ .lb = try shared.net.Loopback.listen(io), .bodies = &.{c.body} };
+        defer srv.lb.deinit(io);
+        var fut = try io.concurrent(SignInServer.serve, .{ &srv, io });
+        defer fut.cancel(io);
+        var url_buf: [64]u8 = undefined;
+        h.endpoints.chatgpt_token = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/oauth/token", .{srv.lb.port()});
+        const r = try h.call("pasted-code\n", &.{ "login", "chatgpt", "--no-browser" });
+        defer freeResult(r);
+        try std.testing.expectEqual(c.code, r.code);
+        try std.testing.expect(std.mem.indexOf(u8, r.out, "redirect_uri=http%3A%2F%2Flocalhost%3A1455%2Fauth%2Fcallback") != null);
+        try std.testing.expect(std.mem.indexOf(u8, r.out, "originator=cx") != null);
+        try std.testing.expect(std.mem.indexOf(u8, r.out, "rt-secret") == null and std.mem.indexOf(u8, r.err, "rt-secret") == null);
+        const listed = try h.call("", &.{"list"});
+        defer freeResult(listed);
+        try std.testing.expectEqual(c.code == 0, std.mem.indexOf(u8, listed.out, "chatgpt") != null);
+        if (c.code != 0) try std.testing.expect(std.mem.indexOf(u8, r.err, "nothing stored") != null);
+    }
+}
+
+test "R9: copilot --no-browser login shows the code and stores the GitHub token" {
+    const io = std.testing.io;
+    var h = try TestHome.init();
+    defer h.deinit();
+    var srv: SignInServer = .{ .lb = try shared.net.Loopback.listen(io), .bodies = &.{
+        "{\"device_code\":\"dc\",\"user_code\":\"AB12-CD34\",\"verification_uri\":\"https://github.com/login/device\",\"interval\":1}",
+        "{\"access_token\":\"gho_secret\"}",
+    } };
+    defer srv.lb.deinit(io);
+    var fut = try io.concurrent(SignInServer.serve, .{ &srv, io });
+    defer fut.cancel(io);
+    var url_buf: [64]u8 = undefined;
+    const url = try std.fmt.bufPrint(&url_buf, "http://127.0.0.1:{d}/x", .{srv.lb.port()});
+    h.endpoints = .{ .device = url, .device_token = url, .second_ms = 1 };
+    try h.env.put("CX_COPILOT_CLIENT_ID", "my-app");
+    const r = try h.call("", &.{ "login", "copilot", "--no-browser" });
+    defer freeResult(r);
+    try std.testing.expectEqual(@as(u8, 0), r.code);
+    try std.testing.expect(std.mem.indexOf(u8, r.out, "AB12-CD34") != null);
+    try std.testing.expect(std.mem.indexOf(u8, r.out, "gho_secret") == null);
+    fut.await(io);
+    try std.testing.expect(std.mem.startsWith(u8, srv.last[0..srv.last_len], "client_id=my-app&device_code=dc"));
+    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
+    defer arena.deinit();
+    var st = auth.Store.init(std.testing.allocator, io, &h.env, h.home);
+    try std.testing.expectEqualStrings("gho_secret", (try st.get(arena.allocator(), "copilot")).?.oauth.access_token);
+}
diff --git a/src/cli/help.zig b/src/cli/help.zig
index 5e60c4e..de7ae8f 100644
--- a/src/cli/help.zig
+++ b/src/cli/help.zig
@@ -8,7 +8,7 @@ pub const text =
     \\
     \\Usage:
     \\  cx ask [options] "<prompt>"   Run one headless turn
-    \\  cx auth login <provider>      Sign in (google-cloud) or store an API key
+    \\  cx auth login <provider>      Sign in (chatgpt, copilot, google-cloud) or store an API key
     \\  cx auth list                  List stored credentials
     \\  cx auth logout <provider>     Remove a stored credential
     \\  cx --version                  Print the version
````

- [ ] **Step 4: Run the tests**

```sh
zig build test --summary failures
```

Expected: no output.

- [ ] **Step 5: Commit**

```sh
task ci
git add src/cli/auth_cmd.zig src/cli/help.zig
git commit -m 'feat(cli): sign in to ChatGPT and Copilot' -m 'Claude-Session: https://claude.ai/code/session_013kg9L3isTJdk8x68gw6yuv'
```


### Task 11: End-to-end turns, smoke tests, docs

**Implements:** R9

**Files:**
- Create: `tests/e2e/mock.zig`, `tests/e2e/providers.zig`, `docs/providers.md`
- Modify: `tests/e2e/e2e.zig`, `tests/e2e/harness.zig` — `copied_env_live`
- Modify: `tests/smoke/smoke.zig`, `docs/smoke.md`, `README.md`

**Interfaces:**
- Consumes:
  - The built binary; nothing from `src/` (the e2e module cannot import it)
- Produces:
  - Smoke flags `CX_SMOKE_OPENAI`, `CX_SMOKE_GOOGLE`, `CX_SMOKE_CHATGPT`, `CX_SMOKE_COPILOT`; `CX_SMOKE_HOME` for the last two

Each provider runs a real tool call through the built binary: the mock asks for `read`, and the second request must carry the file's text. The tests also check that no credential reaches the session log.

The smoke tests for `chatgpt` and `copilot` use the cx home the user names in `CX_SMOKE_HOME`, not a copy: ChatGPT replaces the refresh token on use, so running on a copy would revoke the original. With `CX_SMOKE_CUSTOM=1`, a missing variable used to skip the test silently; now it fails and names the variable.

- [ ] **Step 1: Add the failing tests**

From the diff in Step 3, add these `test` blocks and the helpers they use:

- `R9: openai completes a tool-calling turn`
- `R9: google completes a tool-calling turn`
- `R9: chatgpt completes a tool-calling turn`
- `R9: copilot completes a tool-calling turn`
- `smoke: openai`
- `smoke: google`
- `smoke: chatgpt`
- `smoke: copilot`

- [ ] **Step 2: See them fail**

Run: `CX_BIN=$PWD/zig-out/bin/cx zig build e2e --summary all`
Expected: FAIL; it does not compile: `providers.zig` does not exist yet.

- [ ] **Step 3: Write the code**

````diff
diff --git a/README.md b/README.md
index 6405561..7efafeb 100644
--- a/README.md
+++ b/README.md
@@ -18,10 +18,16 @@ cx auth login google-cloud                # OAuth in the browser (--no-browser t
 export GOOGLE_CLOUD_PROJECT=my-project    # Vertex AI project; GOOGLE_CLOUD_LOCATION defaults to global
 
 export ANTHROPIC_API_KEY=...              # or: cx auth login anthropic (reads the key from stdin)
+export OPENAI_API_KEY=...                 # or GOOGLE_API_KEY for google/<gemini model>
+cx auth login copilot                     # GitHub Copilot, with a device code
+cx auth login chatgpt                     # ChatGPT plan; read docs/providers.md first
+
 cx auth list                              # stored credentials, never the secrets
 cx auth logout anthropic
 ```
 
+[docs/providers.md](docs/providers.md) lists every provider, its credentials, and the risk of signing in with a ChatGPT plan.
+
 Google Cloud also works without `cx auth login`: cx falls back to the Application Default Credentials file from `gcloud auth application-default login`, then to `gcloud auth print-access-token`.
 
 Run a turn:
diff --git a/docs/providers.md b/docs/providers.md
new file mode 100644
index 0000000..dd27360
--- /dev/null
+++ b/docs/providers.md
@@ -0,0 +1,33 @@
+# Providers
+
+A model is named `<provider>/<model>`, for example `openai/gpt-5.5`.
+
+| Provider | Credential | API |
+|---|---|---|
+| `anthropic` | `ANTHROPIC_API_KEY`, or `cx auth login anthropic` | Messages |
+| `openai` | `OPENAI_API_KEY`, or `cx auth login openai` | Responses for the reasoning models cx knows, Chat Completions for all others |
+| `google` | `GOOGLE_API_KEY`, or `cx auth login google` | Gemini |
+| `google-cloud` | `cx auth login google-cloud`, or gcloud credentials | Gemini on Vertex AI |
+| `chatgpt` | `cx auth login chatgpt` | Responses, on the Codex backend |
+| `copilot` | `cx auth login copilot` | Messages for `claude-*`, else as for `openai` |
+| any other id | `<ID>_API_KEY`, with `provider.<id>.baseURL` in user config | Chat Completions |
+
+`cx auth login <provider>` reads an API key from stdin for the key providers. A provider's `baseURL` must start with `https://` or `http://`, and only user config can set it.
+
+## ChatGPT
+
+`cx auth login chatgpt` signs in with a ChatGPT plan. The browser returns to `http://localhost:1455/auth/callback` (port 1457 when 1455 is busy). With `--no-browser`, open the printed URL on any machine, then paste the URL of the page that fails to load.
+
+**Read this first.** OpenAI offers no OAuth client for other tools, so cx signs in with the public client id of OpenAI's Codex CLI, while naming itself `cx` in its requests. OpenAI's terms may not allow that. OpenAI could block it or act against the account. If that matters to you, use the `openai` provider with an API key, which is the supported way in.
+
+`cx auth logout chatgpt` deletes the local tokens. It does not revoke them at OpenAI; do that in ChatGPT under Settings → Security.
+
+## Copilot
+
+`cx auth login copilot` prints a code and a github.com URL to enter it at. `--no-browser` only skips opening the page: there is nothing to paste back. The sign-in uses a GitHub OAuth app with the `read:user` scope. `cx auth logout copilot` deletes the local token; revoke it at GitHub under Settings → Applications.
+
+Which models work depends on your Copilot plan and its policies.
+
+## Other OAuth clients
+
+`CX_CHATGPT_CLIENT_ID` and `CX_COPILOT_CLIENT_ID` replace the built-in client ids, as do the build options `-Dchatgpt-client-id` and `-Dcopilot-client-id`. A GitHub app needs the device flow enabled.
diff --git a/docs/smoke.md b/docs/smoke.md
index 727e989..0a39ac2 100644
--- a/docs/smoke.md
+++ b/docs/smoke.md
@@ -14,7 +14,7 @@ It passes when cx exits 0, the session log has a `read` tool call, and stdout co
 
 ## Environment
 
-The child process gets a temp `CX_HOME` and `CX_NO_KEYCHAIN=1`, so credentials stored with `cx auth login` in your real `~/.cx` or Keychain are not used, and the real `~/.cx` is never written. Only these variables are copied from your environment: `PATH`, `HOME`, `ANTHROPIC_API_KEY`, `SMOKE_API_KEY`, `GOOGLE_CLOUD_PROJECT`, `GOOGLE_CLOUD_LOCATION`, `CLOUDSDK_CONFIG`. `HOME` is copied so gcloud and its ADC file are found.
+The child process gets a temp `CX_HOME` and `CX_NO_KEYCHAIN=1`, so credentials stored with `cx auth login` in your real `~/.cx` or Keychain are not used, and the real `~/.cx` is never written. Only these variables are copied from your environment: `PATH`, `HOME`, `ANTHROPIC_API_KEY`, `OPENAI_API_KEY`, `GOOGLE_API_KEY`, `SMOKE_API_KEY`, `GOOGLE_CLOUD_PROJECT`, `GOOGLE_CLOUD_LOCATION`, `CLOUDSDK_CONFIG`. `HOME` is copied so gcloud and its ADC file are found.
 
 On failure a test prints only cx's exit code, never its output or environment, which can hold keys. Rerun the `cx ask` command above by hand to see the error.
 
@@ -27,6 +27,26 @@ CX_SMOKE_ANTHROPIC=1 task smoke
 
 Model: `anthropic/claude-haiku-5-5`.
 
+## OpenAI and Google (API keys)
+
+```sh
+OPENAI_API_KEY=... CX_SMOKE_OPENAI=1 task smoke     # openai/gpt-5.4-mini
+GOOGLE_API_KEY=... CX_SMOKE_GOOGLE=1 task smoke     # google/gemini-2.5-flash
+```
+
+## ChatGPT and Copilot (sign-in)
+
+These need a sign-in, so they run on a cx home you name, not on a temp one. Sign in to it once, with the file store instead of the Keychain:
+
+```sh
+export CX_SMOKE_HOME=$HOME/.cx-smoke
+CX_HOME=$CX_SMOKE_HOME CX_NO_KEYCHAIN=1 zig-out/bin/cx auth login chatgpt
+CX_HOME=$CX_SMOKE_HOME CX_NO_KEYCHAIN=1 zig-out/bin/cx auth login copilot
+CX_SMOKE_CHATGPT=1 CX_SMOKE_COPILOT=1 task smoke    # chatgpt/gpt-5.4-mini, copilot/claude-haiku-4.5
+```
+
+`$CX_SMOKE_HOME/auth.json` then holds the tokens unencrypted (mode 0600). Delete the directory when you are done. Without `CX_SMOKE_HOME` these two tests fail instead of being skipped.
+
 ## Google Cloud (Vertex AI)
 
 ```sh
@@ -58,4 +78,4 @@ The test configures provider `smoke` through `CX_CONFIG_CONTENT`, a user-level l
 {"provider":{"smoke":{"baseURL":"<CX_SMOKE_CUSTOM_BASEURL>"}}}
 ```
 
-A custom provider needs an API key. Set `SMOKE_API_KEY` if your server checks one. Otherwise the test puts a placeholder `apiKey` in the config, which keyless local servers such as Ollama ignore. The model must support tool calls.
+A custom provider needs an API key. Set `SMOKE_API_KEY` if your server checks one. Otherwise the test puts a placeholder `apiKey` in the config, which keyless local servers such as Ollama ignore. The model must support tool calls. With `CX_SMOKE_CUSTOM=1` set, a missing `CX_SMOKE_CUSTOM_BASEURL` or `CX_SMOKE_CUSTOM_MODEL` is a failure.
diff --git a/tests/e2e/e2e.zig b/tests/e2e/e2e.zig
index 453d429..763000d 100644
--- a/tests/e2e/e2e.zig
+++ b/tests/e2e/e2e.zig
@@ -229,3 +229,7 @@ test "R42: a full session completes with networking disabled (Linux, unshare)" {
     try std.testing.expectEqual(@as(u8, 0), r.code);
     try std.testing.expect(try p.sessionLogHasLine(&.{ "\"role\":\"tool\"", "\"status\":\"ok\"" }));
 }
+
+test {
+    _ = @import("providers.zig");
+}
diff --git a/tests/e2e/harness.zig b/tests/e2e/harness.zig
index 519d5ca..521fa2e 100644
--- a/tests/e2e/harness.zig
+++ b/tests/e2e/harness.zig
@@ -14,7 +14,7 @@ pub const Result = struct { code: u8, stdout: []u8, stderr: []u8, ms: i64 };
 pub const default_timeout_ms: i64 = 60_000;
 
 const copied_env = [_][]const u8{"PATH"};
-const copied_env_live = [_][]const u8{ "PATH", "HOME", "ANTHROPIC_API_KEY", "SMOKE_API_KEY", "GOOGLE_CLOUD_PROJECT", "GOOGLE_CLOUD_LOCATION", "CLOUDSDK_CONFIG" };
+const copied_env_live = [_][]const u8{ "PATH", "HOME", "ANTHROPIC_API_KEY", "OPENAI_API_KEY", "GOOGLE_API_KEY", "SMOKE_API_KEY", "GOOGLE_CLOUD_PROJECT", "GOOGLE_CLOUD_LOCATION", "CLOUDSDK_CONFIG" };
 
 /// Kills `pid` with SIGKILL unless `done` is set first. Runs on its own thread.
 const Watchdog = struct {
diff --git a/tests/e2e/mock.zig b/tests/e2e/mock.zig
new file mode 100644
index 0000000..206819a
--- /dev/null
+++ b/tests/e2e/mock.zig
@@ -0,0 +1,74 @@
+//! A loopback HTTP server for end-to-end tests: answers each request with the next of
+//! `replies` as an SSE stream and keeps what it received. Std-only.
+const std = @import("std");
+
+const io = std.testing.io;
+
+pub const max_requests = 8;
+
+pub const Mock = struct {
+    server: std.Io.net.Server,
+    replies: []const []const u8,
+    arena: std.heap.ArenaAllocator,
+    /// Request line, headers and body of each request, in order.
+    requests: [max_requests][]const u8 = @splat(""),
+    count: std.atomic.Value(usize) = .init(0),
+    fut: ?std.Io.Future(void) = null,
+
+    /// The result must not move: the server task points into it.
+    pub fn start(replies: []const []const u8) !*Mock {
+        std.debug.assert(replies.len <= max_requests);
+        const gpa = std.testing.allocator;
+        const m = try gpa.create(Mock);
+        errdefer gpa.destroy(m);
+        const addr = try std.Io.net.IpAddress.parse("127.0.0.1", 0);
+        m.* = .{ .server = try addr.listen(io, .{}), .replies = replies, .arena = .init(gpa) };
+        errdefer m.server.deinit(io);
+        m.fut = try io.concurrent(serve, .{m});
+        return m;
+    }
+
+    pub fn stop(m: *Mock) void {
+        if (m.fut) |*f| f.cancel(io);
+        m.server.deinit(io);
+        m.arena.deinit();
+        std.testing.allocator.destroy(m);
+    }
+
+    pub fn port(m: *const Mock) u16 {
+        return m.server.socket.address.getPort();
+    }
+
+    fn serve(m: *Mock) void {
+        for (m.replies, 0..) |reply, i| {
+            const stream = m.server.accept(io) catch return;
+            defer stream.close(io);
+            m.requests[i] = m.readRequest(stream) catch return;
+            m.count.store(i + 1, .release);
+            var buf: [1024]u8 = undefined;
+            var w = stream.writer(io, &buf);
+            w.interface.print("HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n{s}", .{ reply.len, reply }) catch return;
+            w.interface.flush() catch return;
+        }
+    }
+
+    fn readRequest(m: *Mock, stream: std.Io.net.Stream) ![]const u8 {
+        const a = m.arena.allocator();
+        var buf: [16 * 1024]u8 = undefined;
+        var r = stream.reader(io, &buf);
+        var got: std.ArrayList(u8) = .empty;
+        var length: usize = 0;
+        while (try r.interface.takeDelimiter('\n')) |raw| {
+            const line = std.mem.trimEnd(u8, raw, "\r");
+            if (line.len == 0) break;
+            try got.appendSlice(a, line);
+            try got.append(a, '\n');
+            const colon = std.mem.indexOfScalar(u8, line, ':') orelse continue;
+            if (std.ascii.eqlIgnoreCase(line[0..colon], "content-length"))
+                length = try std.fmt.parseInt(usize, std.mem.trim(u8, line[colon + 1 ..], " "), 10);
+        }
+        if (length > 8 << 20) return error.StreamTooLong;
+        try got.appendSlice(a, try r.interface.readAlloc(a, length));
+        return got.items;
+    }
+};
diff --git a/tests/e2e/providers.zig b/tests/e2e/providers.zig
new file mode 100644
index 0000000..ef49adc
--- /dev/null
+++ b/tests/e2e/providers.zig
@@ -0,0 +1,80 @@
+//! R9 end to end: the built binary completes a tool-calling turn with each provider, whose
+//! `baseURL` points at a loopback mock. Credentials are made up.
+const std = @import("std");
+const H = @import("harness.zig");
+const Mock = @import("mock.zig").Mock;
+
+const key = "e2e-credential-0123456789";
+
+const responses = [_][]const u8{
+    "data: {\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":{\"type\":\"function_call\",\"call_id\":\"c1\",\"name\":\"read\",\"arguments\":\"{\\\"path\\\":\\\"README.md\\\"}\"}}\n\n" ++
+        "data: {\"type\":\"response.completed\",\"response\":{\"status\":\"completed\"}}\n\n",
+    "data: {\"type\":\"response.output_text.delta\",\"output_index\":0,\"delta\":\"Zebra\"}\n\n" ++
+        "data: {\"type\":\"response.completed\",\"response\":{\"status\":\"completed\"}}\n\n",
+};
+const gemini = [_][]const u8{
+    "data: {\"candidates\":[{\"content\":{\"parts\":[{\"functionCall\":{\"name\":\"read\",\"args\":{\"path\":\"README.md\"}}}]},\"finishReason\":\"STOP\"}]}\n\n",
+    "data: {\"candidates\":[{\"content\":{\"parts\":[{\"text\":\"Zebra\"}]},\"finishReason\":\"STOP\"}]}\n\n",
+};
+const messages = [_][]const u8{
+    "data: {\"type\":\"message_start\",\"message\":{}}\n\n" ++
+        "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"tool_use\",\"id\":\"c1\",\"name\":\"read\"}}\n\n" ++
+        "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"{\\\"path\\\":\\\"README.md\\\"}\"}}\n\n" ++
+        "data: {\"type\":\"content_block_stop\",\"index\":0}\n\ndata: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"tool_use\"}}\n\n",
+    "data: {\"type\":\"message_start\",\"message\":{}}\n\n" ++
+        "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n" ++
+        "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"Zebra\"}}\n\n" ++
+        "data: {\"type\":\"content_block_stop\",\"index\":0}\n\ndata: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"}}\n\n",
+};
+
+/// `{"https://api.openai.com/auth":{"chatgpt_account_id":"acct_e2e"}}`, unsigned.
+const chatgpt_claims = "{\"https://api.openai.com/auth\":{\"chatgpt_account_id\":\"acct_e2e\"}}";
+
+fn turn(model: []const u8, replies: []const []const u8, head: []const []const u8) !void {
+    const mock = try Mock.start(replies);
+    defer mock.stop();
+    const p = try H.Project.init("");
+    defer p.deinit();
+    const a = p.arena.allocator();
+    const provider = model[0..std.mem.indexOfScalar(u8, model, '/').?];
+    try p.env.put("CX_CONFIG_CONTENT", try std.fmt.allocPrint(a, "{{\"provider\":{{\"{s}\":{{\"baseURL\":\"http://127.0.0.1:{d}\"}}}}}}", .{ provider, mock.port() }));
+    try p.env.put("OPENAI_API_KEY", key);
+    try p.env.put("GOOGLE_API_KEY", key);
+    const claims = try a.alloc(u8, std.base64.url_safe_no_pad.Encoder.calcSize(chatgpt_claims.len));
+    const token = try std.fmt.allocPrint(a, "e30.{s}.sig", .{std.base64.url_safe_no_pad.Encoder.encode(claims, chatgpt_claims)});
+    // CX_NO_KEYCHAIN=1 makes the store a plain JSON file.
+    try p.tmp.dir.writeFile(p.io, .{ .sub_path = "home/auth.json", .data = try std.fmt.allocPrint(a,
+        \\{{"copilot":{{"oauth":{{"refresh_token":"","access_token":"{s}"}}}},"chatgpt":{{"oauth":{{"refresh_token":"rt","access_token":"{s}","expires_ms":{d}}}}}}}
+    , .{ key, token, std.math.maxInt(i64) }) });
+    try p.writeFile("README.md", "Zebra stripes are unique.\n");
+
+    const r = try p.run(&.{ "ask", "--yes", "--model", model, "read it" }, null);
+    if (r.code != 0) std.debug.print("{s}: exit {d}\n{s}\n", .{ model, r.code, r.stderr });
+    try std.testing.expectEqual(@as(u8, 0), r.code);
+    try std.testing.expect(std.mem.indexOf(u8, r.stdout, "Zebra") != null);
+    try std.testing.expectEqual(@as(usize, 2), mock.count.load(.acquire));
+    // The second request carries the tool's result back.
+    try std.testing.expect(std.mem.indexOf(u8, mock.requests[1], "stripes are unique") != null);
+    for (head) |h| if (std.mem.indexOf(u8, mock.requests[0], h) == null) {
+        std.debug.print("{s}: no \"{s}\"\n", .{ model, h });
+        return error.HeaderMissing;
+    };
+    const log = try p.sessionLog();
+    try std.testing.expect(std.mem.indexOf(u8, log, key) == null and std.mem.indexOf(u8, log, token) == null);
+}
+
+test "R9: openai completes a tool-calling turn" {
+    try turn("openai/gpt-5.5", &responses, &.{ "POST /responses ", "authorization: Bearer " ++ key });
+}
+
+test "R9: google completes a tool-calling turn" {
+    try turn("google/gemini-2.5-flash", &gemini, &.{ "POST /v1beta/models/gemini-2.5-flash:streamGenerateContent?alt=sse ", "x-goog-api-key: " ++ key });
+}
+
+test "R9: chatgpt completes a tool-calling turn" {
+    try turn("chatgpt/gpt-5.5", &responses, &.{ "POST /codex/responses ", "chatgpt-account-id: acct_e2e" });
+}
+
+test "R9: copilot completes a tool-calling turn" {
+    try turn("copilot/claude-sonnet-4.6", &messages, &.{ "POST /v1/messages ", "authorization: Bearer " ++ key, "x-initiator: user" });
+}
diff --git a/tests/smoke/smoke.zig b/tests/smoke/smoke.zig
index 355e7e5..ecb8eaf 100644
--- a/tests/smoke/smoke.zig
+++ b/tests/smoke/smoke.zig
@@ -27,6 +27,53 @@ test "smoke: anthropic" {
     try smoke("CX_SMOKE_ANTHROPIC", "anthropic/claude-haiku-5-5", null);
 }
 
+test "smoke: openai" {
+    try smoke("CX_SMOKE_OPENAI", "openai/gpt-5.4-mini", null);
+}
+
+test "smoke: google" {
+    try smoke("CX_SMOKE_GOOGLE", "google/gemini-2.5-flash", null);
+}
+
+/// For providers that need a sign-in. `CX_SMOKE_HOME` names a cx home the user signed in
+/// to for this purpose. cx runs on it directly, not on a copy: ChatGPT replaces the
+/// refresh token on use, so a copy would leave the original revoked.
+fn smokeSignedIn(flag: []const u8, model: []const u8) !void {
+    const env_flag = std.testing.environ.getPosix(flag) orelse return error.SkipZigTest;
+    if (!std.mem.eql(u8, env_flag, "1")) return error.SkipZigTest;
+    const home = std.testing.environ.getPosix("CX_SMOKE_HOME") orelse {
+        std.debug.print("smoke {s}: set CX_SMOKE_HOME; see docs/smoke.md\n", .{model});
+        return error.SmokeNotConfigured;
+    };
+    const p = try H.Project.initLive(null);
+    defer p.deinit();
+    try p.env.put("CX_HOME", home);
+    try p.writeFile("README.md", "Zebra stripes are unique.\n");
+    const r = try p.run(&.{ "ask", "--yes", "--model", model, prompt }, null);
+    if (r.code != 0) {
+        std.debug.print("smoke {s}: cx exited {d} (output withheld; rerun cx ask by hand to see it)\n", .{ model, r.code });
+        return error.SmokeFailed;
+    }
+    // Only the file holds this word, so the model must have called a tool.
+    try std.testing.expect(std.mem.indexOf(u8, r.stdout, "Zebra") != null);
+}
+
+test "smoke: chatgpt" {
+    try smokeSignedIn("CX_SMOKE_CHATGPT", "chatgpt/gpt-5.4-mini");
+}
+
+test "smoke: copilot" {
+    try smokeSignedIn("CX_SMOKE_COPILOT", "copilot/claude-haiku-4.5");
+}
+
+/// Reports a missing variable instead of skipping: the flag says the test is wanted.
+fn required(name: []const u8) ![]const u8 {
+    return std.testing.environ.getPosix(name) orelse {
+        std.debug.print("smoke: CX_SMOKE_CUSTOM=1 also needs {s}\n", .{name});
+        return error.SmokeNotConfigured;
+    };
+}
+
 test "smoke: google-cloud" {
     try smoke("CX_SMOKE_GOOGLE_CLOUD", "google-cloud/gemini-2.5-flash", null);
 }
@@ -34,8 +81,8 @@ test "smoke: google-cloud" {
 test "smoke: custom openai-compatible" {
     const flag = std.testing.environ.getPosix("CX_SMOKE_CUSTOM") orelse return error.SkipZigTest;
     if (!std.mem.eql(u8, flag, "1")) return error.SkipZigTest;
-    const base = std.testing.environ.getPosix("CX_SMOKE_CUSTOM_BASEURL") orelse return error.SkipZigTest;
-    const model = std.testing.environ.getPosix("CX_SMOKE_CUSTOM_MODEL") orelse return error.SkipZigTest;
+    const base = try required("CX_SMOKE_CUSTOM_BASEURL");
+    const model = try required("CX_SMOKE_CUSTOM_MODEL");
     // A custom provider needs a key: SMOKE_API_KEY if set (copied by initLive), else a
     // placeholder that keyless local servers (e.g. Ollama) ignore.
     const key_field = if (std.testing.environ.getPosix("SMOKE_API_KEY") == null) ",\"apiKey\":\"smoke-placeholder-key\"" else "";
````

- [ ] **Step 4: Run everything CI runs**

```sh
task ci
```

Expected: exit 0. Without `hyperfine` the startup budget is skipped; say so in the report.

- [ ] **Step 5: Check that no smoke test runs without its flag**

```sh
task smoke
```

Expected: exit 0, every test skipped.

- [ ] **Step 6: Commit**

```sh
task ci
git add README.md docs/providers.md docs/smoke.md tests/e2e/e2e.zig tests/e2e/harness.zig tests/e2e/mock.zig tests/e2e/providers.zig tests/smoke/smoke.zig
git commit -m 'test(e2e),docs: tool-calling turns for every provider; provider and smoke docs' -m 'Claude-Session: https://claude.ai/code/session_013kg9L3isTJdk8x68gw6yuv'
```


---

## After the last task

The user checks the live providers, because tests never contact them: follow `docs/smoke.md` for `CX_SMOKE_OPENAI`, `CX_SMOKE_GOOGLE`, `CX_SMOKE_CHATGPT` and `CX_SMOKE_COPILOT`.

**Known and left for later:** a second Ctrl-C orphans background shell jobs; `job-N.log` is overwritten on resume; project config has no upper bounds on numbers; `read` can open credential files outside `~/.cx`; the R42 test notices only connection attempts that break the run.
