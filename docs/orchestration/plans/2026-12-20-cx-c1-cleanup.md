# cx C1 Cleanup: Flaky Tests, Budgets and Real Bugs Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use orchestration:sdd (recommended), orchestration:sdd-slim (mechanical low-risk work), or orchestration:exec-plan (separate session) to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** Make CI trustworthy (three flaky tests fixed, the startup budget really measured), carry out four user decisions, and fix the 25 bugs earlier milestones left open.

**Architecture:** Sixteen small tasks, one area each, in the spec's order: flaky tests first so every later `task ci` is trustworthy, then the startup timer, then the new-session spawn (its own file `src/shared/spawn.zig`) and its wiring, then sessions, agents, UI, gateway, permissions, compaction/skills/hooks, MCP, git, ACP, LSP and workflow. The size baseline is refreshed in the last task, from the last code commit.

**Tech Stack:** Zig 0.17.1 std only, go-task v3, the repository's e2e harness, fake provider and fake MCP/LSP servers.

**Spec:** `docs/orchestration/specs/2026-12-20-cx-c1-cleanup-design.md` (R1–R34).

**Base:** branch `c1-cleanup` from `main` at the commit that adds this plan. Before Task 1, run `task ci` in the working tree (expected: exit 0).

## Global Constraints

- Zig 0.17.1, std only; `build.zig.zon` keeps `.dependencies = .{}`. No third-party Zig or C code.
- Targets: macOS arm64, Linux x86_64, Linux arm64. Every requirement holds on all three.
- The release binary (macOS arm64, ReleaseSmall, stripped) stays ≤ 5 MiB. `cx --help` and `cx --version` start in ≤ 5 ms median.
- No source file over 1,500 lines (`scripts/check-file-size.sh`, no exemptions). Files this milestone touches that are near it: `src/ui/app.zig` 1,302, `src/gateway/stream.zig` 1,288, `src/shared/process.zig` 1,279, `src/ui/run.zig` 1,096, `tests/e2e/ui.zig` 1,086. New code goes into new files where these would grow past about 1,400.
- Each `src/<module>/` has a front door `src/<module>/<module>.zig`; cross-module imports target only front doors.
- All HTTP goes through `src/shared/net.zig`. No telemetry. No network or blocking disk I/O before first paint.
- Pass allocators explicitly. Every queue, buffer, list and log has a hard byte or count cap; the new values are in the Design limits table.
- Secrets never reach logs, sessions or error messages; redact through `src/shared/secret.zig` and the gateway's redaction.
- Repo-sourced text (AGENTS.md, project config, `.git` files, tool output) is data, never authority.
- Child processes get `AI_AGENT=cx`.
- State lives in `~/.cx/` (`CX_HOME`); env prefix `CX_`.
- Every parser of outside bytes has a fuzz target registered in `tests/fuzz/targets.json`.
- Tests never touch the real `~/.cx`, Keychain or `~/.gitconfig`, real providers or the network.
- `task ci` passes before every commit.

These conventions bind every task too:

- Every commit message ends with the line `Claude-Session: https://claude.ai/code/session_013kg9L3isTJdk8x68gw6yuv`. Messages follow the repo's style, e.g. `fix(mcp): … (C1 R21)`.
- `task ci` takes 6–20 minutes. Two warnings are known and harmless until Task 2 and Task 16 land: "binary grew … since baseline" and "hyperfine not installed". Never run `task smoke`.
- Unit tests: `zig build test -Dtest-filter="<text>" --summary failures`. Every test this plan adds has `C1 R<n>` in its name.
- Zig 0.17.1 rejects `"x"**n` without spaces around `**`; for long test text use `@import("fuzz_seed").repeat("x", n)` or a loop.
- No `else` prong on an exhaustive switch over an error set. A `std.Io` `error.Canceled` is never swallowed: it propagates, or is mapped to a cancelled status after `io.recancel()`.
- Git in tests: `vcs.testing.TestRepo` (unit) or the e2e harness's isolated repo, always with `HOME` in a temp folder, `GIT_CONFIG_GLOBAL=/dev/null`, `GIT_CONFIG_NOSYSTEM=1`.
- After each code step, run `wc -l` on grown files; none may pass 1,500.

## Spec Coverage

| Requirement | Task(s) |
|---|---|
| R1: MCP shutdown test checks groups, not stdin lines | Task 1 |
| R2: `/clear` e2e waits for idle; `zig build e2e -Dtest-filter` | Task 1 |
| R3: Esc e2e waits for counts and the session log | Task 1 |
| R4: startup timer without hyperfine | Task 2 |
| R5: size baseline refreshed | Task 16 |
| R6: `Command.spawn` with `new_session` (fork/setsid/exec) | Task 3 |
| R7: shell tool and shell jobs start with no terminal; docs | Task 4 |
| R8: `cx -c` continues the session used last | Task 5 |
| R9: a blocked first message removes its new session | Task 5 |
| R10: `--agent` model wins on resume unless `--model` | Task 6 |
| R26: `.cx/agents` == `~/.cx/agents` read once | Task 6 |
| R27: duplicate task id only within one reply | Task 7 |
| R28: cut-off final step is `capped` | Task 7 |
| R11: Ctrl-O row and byte caps | Task 8 |
| R12: arrows are early keys on the trust question | Task 8 |
| R13: picker title wraps | Task 8 |
| R14: quota error inside a Chat Completions stream not retried | Task 9 |
| R15: Google token invalidate takes the rejected token | Task 9 |
| R16: absolute patterns also match their real folder | Task 10 |
| R17: lock files opened without blocking | Task 10 |
| R18: cancelled compaction charges reach `/cost` | Task 11 |
| R19: skill `SKILL.md` containment re-check | Task 11 |
| R20: Stop hook block after cancel stores nothing | Task 11 |
| R21: `destroyConn` 5 s limit, then leak | Task 12 |
| R22: MCP request with a bad id gets -32600 | Task 12 |
| R23: `worktreeMain` checks both links; fuzz `worktree_gitdir` | Task 13 |
| R24: `entryOf` prefers byte matches | Task 13 |
| R25: `--end-of-options` in `diffOf`/`redDiff` | Task 13 |
| R29: ACP `acp_turn` in meta | Task 14 |
| R30: failed `session/load` evicts nothing | Task 14 |
| R31: ACP drain recancel | Task 14 |
| R32: LSP `give` deadline after eviction | Task 15 |
| R33: LSP leaks reported; `Runtime.leaked()` | Task 15 |
| R34: red-diff guard line cap and cancel points | Task 16 |

---
### Task 1: The three flaky tests, and a test filter for `zig build e2e`

**Implements:** R1, R2, R3

**Files:**
- Modify: `src/mcp/manager_test.zig` — the test "R17: shutdown ends every server at once, closing stdin first" (about lines 298-319): renamed, counts groups with `startedGroupsGone` instead of `stdin_closed` lines
- Modify: `build.zig` — `build`: the `test-filter` option's help text, and `e2e_tests` gets `.filters` (about lines 95 and 133)
- Modify: `tests/e2e/term.zig` — `Term`: new `waitCount`, `waitCountWithin`; a new test at the end of the file
- Modify: `tests/e2e/harness.zig` — `Project`: new `waitForSessionLogCount` after `waitForSessionLogContaining` (about line 314)
- Modify: `tests/e2e/e2e.zig` — the `test { … }` block at the end: `_ = @import("term.zig");`
- Modify: `tests/e2e/ui.zig` — the tests "R11: Esc stops a running command and a permission prompt in time" (about lines 575-610) and "R27: /clear forgets what was read, stops jobs and starts a new session" (about lines 777-807)
- Test: `tests/e2e/term.zig`

**Interfaces:**
- Consumes:
  - `src/mcp/manager_test.zig`: `fn startedGroupsGone(r: *Rig) !usize` (counts the fake's `"event":"start"` lines and checks each group is gone with `support.groupGone(pid, 5000)`); `Rig.init() !*Rig`, `Rig.start(r, user, project, trusted) !void`, `Rig.server(r, name, script, project) !config.McpServer`, `Rig.waitState(r, name, want, ms) !manager.View`, `r.m.shutdown()`.
  - `tests/e2e/term.zig`: `pub const wait_ms = 10_000;`, `pub fn nowMs() i64`, `Term.pump(t: *Term) !bool` (private, same struct), `Term.all(t: *const Term) ![]u8` (caller frees with `gpa`), `Term.start(p: *H.Project, args: []const []const u8) !*Term`, `Term.send`, `Term.see`, `Term.deinit`.
  - `tests/e2e/harness.zig`: `Project.init(script_jsonl: []const u8) !*Project`, `Project.sessionLog(p: *Project) ![]u8` (arena-owned), `Project.io`.
  - `tests/e2e/ui.zig`: `pub fn idle(t: *Term) !void`, `pub fn settle() !void`, `const cancelled_turn = "{\"turn_end\":{\"status\":\"cancelled\"}}";`.
- Produces:
  - `Term.waitCount(t: *Term, text: []const u8, n: usize) !void` — until `text` appears exactly `n` times in scrollback and screen, up to `wait_ms`; else prints the screen and returns `error.WrongCount`.
  - `Term.waitCountWithin(t: *Term, text: []const u8, n: usize, ms: i64) !void` — the same with its own limit.
  - `Project.waitForSessionLogCount(p: *Project, needle: []const u8, n: usize, timeout_ms: i64) ![]u8` — polls the session log every 50 ms until it holds `needle` exactly `n` times and returns that log (arena-owned); else prints the count and returns `error.Timeout`.
  - `zig build e2e -Dtest-filter=<text>` runs only the e2e tests whose name contains `<text>`, never from the cache.

- [ ] **Step 1: R1 — rewrite the MCP shutdown test**

In `src/mcp/manager_test.zig`, replace the whole test "R17: shutdown ends every server at once, closing stdin first" with:

```zig
test "R17: shutdown ends every server at once (C1 R1)" {
    const r = try Rig.init();
    defer r.deinit();
    const s = "{\"log\":\"LOG\",\"linger_ms\":30000}";
    try r.start(&.{ try r.server("a", s, false), try r.server("b", s, false), try r.server("c", s, false) }, &.{}, false);
    for ([_][]const u8{ "a", "b", "c" }) |n| _ = try r.waitState(n, .ready, 5000);
    const t0 = Io.Timestamp.now(io, .awake).toMilliseconds();
    r.m.shutdown();
    // Three servers that never exit by themselves: 500 ms each at once, plus the kills.
    try std.testing.expect(Io.Timestamp.now(io, .awake).toMilliseconds() - t0 < 3000);
    // C1 R1: every server ended, whether it saw its stdin close in time or was killed at the
    // deadline. Not by the log's `stdin_closed`: a fake that was not scheduled within the grace
    // never writes it. That stdin closes first is `stdio_test.zig`'s R17 test, with `waitLog`.
    try std.testing.expectEqual(@as(usize, 3), try startedGroupsGone(r));
}
```

- [ ] **Step 2: Run it**

Run: `zig build test -Dtest-filter="R17: shutdown ends every server" --summary failures`
Expected: PASS (the change takes out an assertion that failed now and then; there is no red state to show).
Run: `grep -n "std.mem.count(u8, log, \"\\\"event\\\":\\\"stdin_closed" src/mcp/manager_test.zig`
Expected: no output, exit 1: no test counts `stdin_closed` lines any more. (`grep -c stdin_closed` still finds 3: the new test's comment, the comment in "R17: shutdown ends by one deadline …", and the `waitLog` in another test, which stay.)
Run: `zig build test -Dtest-filter="R17: shutdown closes stdin first" --summary failures`
Expected: PASS (the single-server proof in `src/mcp/stdio_test.zig` still waits for `"event":"stdin_closed"` with `p.waitLog`).

- [ ] **Step 3: R2 — the e2e step takes `-Dtest-filter`**

In `build.zig`, replace the `test_filter` option line with:

```zig
    const test_filter = b.option([]const u8, "test-filter", "Run only unit or e2e tests whose name contains this text, every time");
```

and in the `e2e` block replace `const e2e_tests = b.addTest(.{ .root_module = e2e_mod });` with:

```zig
        // C1 R2: `zig build e2e -Dtest-filter=<text>` repeats one test; `has_side_effects` below
        // already keeps every e2e run out of the cache.
        const e2e_tests = b.addTest(.{ .root_module = e2e_mod, .filters = if (test_filter) |f| b.allocator.dupe([]const u8, &.{f}) catch @panic("OOM") else &.{} });
```

(`test_filter` is declared before the `e2e` block in the same function; `run_e2e.has_side_effects = true;` stays as it is.)

- [ ] **Step 4: Check the filter**

Run: `zig build && CX_BIN=$PWD/zig-out/bin/cx zig build e2e -Dtest-filter="R27: /clear forgets" --summary all`
Expected: exit 0; the `run test` line of the summary shows 1 test passed (before Step 3 it ran every e2e test).
Run the same command a second time.
Expected: the test runs again (the summary shows the run step executed, not cached).

- [ ] **Step 5: R3 — write the failing harness test**

Append to `tests/e2e/term.zig`:

```zig
test "C1 R3: waitCount returns once the count is reached, and fails with a dump after its time" {
    const p = try H.Project.init("{\"text\":\"Finished.\"}\n");
    defer p.deinit();
    const t = try Term.start(p, &.{});
    defer t.deinit();
    // Keys sent before cx is in raw mode would be echoed and turned into a line.
    try t.see("fake/m · build · ask");
    try t.send("go\r");
    try t.waitCount("Finished.", 1);
    // Never twice: the wait ends after its own limit, not `wait_ms`.
    const began = nowMs();
    try std.testing.expectError(error.WrongCount, t.waitCountWithin("Finished.", 2, 300));
    try std.testing.expect(nowMs() - began < 2000);
    // The session log: once the turn has ended there, and never twice.
    _ = try p.waitForSessionLogCount("{\"turn_end\":", 1, wait_ms);
    try std.testing.expectError(error.Timeout, p.waitForSessionLogCount("{\"turn_end\":", 2, 300));
}
```

In `tests/e2e/e2e.zig`, add one line to the `test { … }` block at the end of the file, after `_ = @import("workflows.zig");`:

```zig
    _ = @import("term.zig");
```

- [ ] **Step 6: Run it to see it fail**

Run: `zig build && CX_BIN=$PWD/zig-out/bin/cx zig build e2e -Dtest-filter="C1 R3" --summary failures`
Expected: FAIL to compile: `no field or member function named 'waitCount' in 'term.Term'`.

- [ ] **Step 7: Write `waitCount` and `waitForSessionLogCount`**

In `tests/e2e/term.zig`, inside `Term`, right after `pub fn count(…)`, add:

```zig
    /// Until `text` appears exactly `n` times in scrollback and screen, up to `wait_ms` (C1 R3).
    pub fn waitCount(t: *Term, text: []const u8, n: usize) !void {
        return t.waitCountWithin(text, n, wait_ms);
    }

    /// `waitCount` with its own limit in milliseconds.
    pub fn waitCountWithin(t: *Term, text: []const u8, n: usize, ms: i64) !void {
        const end = nowMs() + ms;
        while (true) {
            const s = try t.all();
            defer gpa.free(s);
            if (!t.vt.in_update and std.mem.count(u8, s, text) == n) return;
            if (nowMs() > end) {
                std.debug.print("want {d} times: {s}\n----\n{s}\n----\n", .{ n, text, s });
                return error.WrongCount;
            }
            _ = try t.pump();
        }
    }
```

In `tests/e2e/harness.zig`, inside `Project`, right after `waitForSessionLogContaining`, add:

```zig
    /// Polls the session log until it holds `needle` exactly `n` times, and returns that log
    /// (C1 R3). A turn's end is written after its cards are painted.
    pub fn waitForSessionLogCount(p: *Project, needle: []const u8, n: usize, timeout_ms: i64) ![]u8 {
        const t0 = std.Io.Timestamp.now(p.io, .awake).toMilliseconds();
        var last: usize = 0;
        while (std.Io.Timestamp.now(p.io, .awake).toMilliseconds() - t0 < timeout_ms) {
            if (p.sessionLog()) |log| {
                last = std.mem.count(u8, log, needle);
                if (last == n) return log;
            } else |_| {}
            try p.io.sleep(.fromMilliseconds(50), .awake);
        }
        std.debug.print("the session log has {d} times, not {d}: {s}\n", .{ last, n, needle });
        return error.Timeout;
    }
```

- [ ] **Step 8: Run it to see it pass**

Run: `CX_BIN=$PWD/zig-out/bin/cx zig build e2e -Dtest-filter="C1 R3" --summary failures`
Expected: PASS (the test prints one "want 2 times" dump and one "the session log has 1 times, not 2" line; both are expected).

- [ ] **Step 9: R3 — the Esc test waits for its counts and the log**

In `tests/e2e/ui.zig`, in the test "R11: Esc stops a running command and a permission prompt in time", replace these lines:

```zig
    try t.see("– read");
    try t.count("(cancelled, ", 3);
    try expect(term.nowMs() - second < 500);
    const log = try p.sessionLog();
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, log, "{\"turn_end\":{\"status\":\"cancelled\"}}"));
    try expect(!contains(log, "\"denied\""));
```

with:

```zig
    try t.see("– read");
    try expect(term.nowMs() - second < 500);
    // C1 R3: the second turn ends, and logs its end, after its cards are painted.
    try t.waitCount("\ncancelled\n", 2);
    try t.waitCount("(cancelled, ", 3);
    const log = try p.waitForSessionLogCount(cancelled_turn, 2, term.wait_ms);
    try expect(!contains(log, "\"denied\""));
```

- [ ] **Step 10: R2 — the `/clear` test waits for an idle UI**

In `tests/e2e/ui.zig`, in the test "R27: /clear forgets what was read, stops jobs and starts a new session", replace:

```zig
    try t.see("new session");
    try expect(H.groupGoneWithin(try p.readPidFile("pid"), 3000));
    try t.send("change it\r");
```

with:

```zig
    try t.see("new session");
    // C1 R2: as before /clear, the UI is idle before the next message.
    try idle(t);
    try settle(); // Enter does nothing right after an answer
    try expect(H.groupGoneWithin(try p.readPidFile("pid"), 3000));
    try t.send("change it\r");
```

- [ ] **Step 11: Check the sizes**

Run: `wc -l tests/e2e/ui.zig tests/e2e/term.zig tests/e2e/harness.zig`
Expected: about 1,091, 210 and 381; none over 1,500.

- [ ] **Step 12: Run each changed e2e test 20 times in a row**

Run: `zig build && for i in $(seq 20); do CX_BIN=$PWD/zig-out/bin/cx zig build e2e -Dtest-filter="R27: /clear forgets" --summary failures || exit 1; done`
Expected: exit 0 after 20 runs. If a run fails, the screen dump names the wait that failed; the task stays open until 20 in a row pass (spec Risks, F2).
Run: `for i in $(seq 20); do CX_BIN=$PWD/zig-out/bin/cx zig build e2e -Dtest-filter="R11: Esc stops" --summary failures || exit 1; done`
Expected: exit 0 after 20 runs.

- [ ] **Step 13: Run `task ci` and commit**

Run: `task ci`
Expected: exit 0 (the known "binary grew" and "hyperfine not installed" warnings may show).

```bash
git add src/mcp/manager_test.zig build.zig tests/e2e/term.zig tests/e2e/harness.zig tests/e2e/e2e.zig tests/e2e/ui.zig
git commit -m "test: MCP shutdown test counts groups, not stdin lines; /clear and Esc e2e tests wait for idle, counts and the log; zig build e2e -Dtest-filter (C1 R1, R2, R3)

Claude-Session: https://claude.ai/code/session_013kg9L3isTJdk8x68gw6yuv"
```

---

### Task 2: The startup timer without hyperfine

**Implements:** R4

**Files:**
- Create: `scripts/bench_startup.zig` — the timing program (`main`, `medianNs`, `report`)
- Create: `scripts/tests/bench_selftest.sh` — the self-test of the script with `CX_BENCH_TIMER=zig`
- Modify: `build.zig` — `build`: new step `bench-startup` (after the `schema` step, about line 93)
- Modify: `scripts/bench-startup.sh` — the whole script
- Modify: `Taskfile.yml` — task `bench`: runs the self-test
- Test: `scripts/tests/bench_selftest.sh`

**Interfaces:**
- Consumes: `std.process.Init` (`init.io`, `init.minimal.args.iterate()`), `std.process.spawn(io: Io, options: SpawnOptions) SpawnError!Child`, `Child.wait(child: *Child, io: Io) WaitError!Term`, `std.Io.Timestamp.now(io, .awake)` and `Timestamp.durationTo(from, to) Duration` (`.nanoseconds: i96`), `std.Io.File.stdout().writeStreamingAll(io, bytes)`, `b.addExecutable`, `b.addInstallArtifact(artifact, .{})`, `b.graph.host`, optimize mode `.fast`.
- Produces:
  - `zig build bench-startup`: builds and installs `zig-out/bin/cx-bench-startup` and runs nothing.
  - `zig-out/bin/cx-bench-startup <bin>`: prints `<bin> --help: median <x.xx> ms` and `<bin> --version: median <x.xx> ms`; exit 0, 1 (a median over 5.00 ms) or 2 (a run exited non-zero, was killed, or could not start).
  - `scripts/bench-startup.sh [bin]`: prints `startup timer: hyperfine` or `startup timer: zig`; exit 0, 1 (over budget twice) or 2 (a run failed; no retry).

- [ ] **Step 1: Write the failing self-test**

Create `scripts/tests/bench_selftest.sh` (then `chmod +x scripts/tests/bench_selftest.sh`):

```bash
#!/usr/bin/env bash
# C1 R4: the startup check with the Zig timer fails a slow binary after its one retry (exit 1)
# and a binary that fails at once, with no retry (exit 2).
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd)
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
printf '#!/bin/sh\nsleep 0.02\n' > "$tmp/slow"
printf '#!/bin/sh\nexit 3\n' > "$tmp/fails"
chmod +x "$tmp/slow" "$tmp/fails"
set +e
CX_BENCH_TIMER=zig "$root/scripts/bench-startup.sh" "$tmp/slow" > "$tmp/slow.out" 2>&1; slow=$?
CX_BENCH_TIMER=zig "$root/scripts/bench-startup.sh" "$tmp/fails" > "$tmp/fails.out" 2>&1; fails=$?
set -e
[ "$slow" -eq 1 ] || { echo "FAIL: a slow binary gave exit $slow, not 1"; cat "$tmp/slow.out"; exit 1; }
grep -q "startup timer: zig" "$tmp/slow.out" || { echo "FAIL: the timer is not named"; cat "$tmp/slow.out"; exit 1; }
grep -q "over budget, retrying once" "$tmp/slow.out" || { echo "FAIL: no retry for a slow binary"; cat "$tmp/slow.out"; exit 1; }
[ "$fails" -eq 2 ] || { echo "FAIL: a failing binary gave exit $fails, not 2"; cat "$tmp/fails.out"; exit 1; }
if grep -q "retrying" "$tmp/fails.out"; then echo "FAIL: a failing binary was retried"; cat "$tmp/fails.out"; exit 1; fi
echo "bench self-test OK"
```

- [ ] **Step 2: Run it to see it fail**

Run: `bash scripts/tests/bench_selftest.sh`
Expected: exit 1 with `FAIL: a slow binary gave exit 0, not 1` (no hyperfine: today's script skips and exits 0) or `FAIL: the timer is not named` (hyperfine installed: the slow binary already exits 1, but today's script prints no `startup timer: zig` line).

- [ ] **Step 3: Write the timing program**

Create `scripts/bench_startup.zig`:

```zig
//! C1 R4: times `<bin> --help` and `<bin> --version` without hyperfine. Each run starts the
//! binary directly (no shell, as `hyperfine -N`), with stdin, stdout and stderr on /dev/null,
//! and is timed with the monotonic clock from just before the start to just after the wait.
//! 10 untimed runs, then 50 timed ones, per command.
//!
//! Prints `<bin> <flag>: median <x.xx> ms` for each. Exit 0; 1 when a median is over 5.00 ms;
//! 2 when a run exits non-zero, is killed, or cannot start.
//! Built by `zig build bench-startup` as `zig-out/bin/cx-bench-startup`; run by
//! `scripts/bench-startup.sh`.
const std = @import("std");
const Io = std.Io;

const warmup_runs = 10;
const timed_runs = 50;
const budget_ns: i96 = 5 * std.time.ns_per_ms;
const flags = [_][]const u8{ "--help", "--version" };

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    var it = init.minimal.args.iterate();
    _ = it.next();
    const bin = it.next() orelse {
        std.debug.print("usage: cx-bench-startup <bin>\n", .{});
        std.process.exit(2);
    };
    var over = false;
    for (flags) |flag| {
        const median = medianNs(io, bin, flag) catch |e| {
            std.debug.print("{s} {s}: {t}\n", .{ bin, flag, e });
            std.process.exit(2);
        };
        try report(io, bin, flag, median);
        if (median > budget_ns) over = true;
    }
    if (over) std.process.exit(1);
}

/// One run of `bin flag`; its time in nanoseconds. `error.RunFailed` when it did not exit 0.
fn once(io: Io, bin: []const u8, flag: []const u8) !i96 {
    const t0 = Io.Timestamp.now(io, .awake);
    var child = try std.process.spawn(io, .{ .argv = &.{ bin, flag }, .stdin = .ignore, .stdout = .ignore, .stderr = .ignore });
    const term = try child.wait(io);
    const t1 = Io.Timestamp.now(io, .awake);
    if (!term.success()) return error.RunFailed;
    return t0.durationTo(t1).nanoseconds;
}

fn medianNs(io: Io, bin: []const u8, flag: []const u8) !i96 {
    for (0..warmup_runs) |_| _ = try once(io, bin, flag);
    var times: [timed_runs]i96 = undefined;
    for (&times) |*t| t.* = try once(io, bin, flag);
    std.mem.sort(i96, &times, {}, std.sort.asc(i96));
    return @divFloor(times[timed_runs / 2 - 1] + times[timed_runs / 2], 2);
}

fn report(io: Io, bin: []const u8, flag: []const u8, ns: i96) !void {
    // Hundredths of a millisecond, rounded.
    const hundredths: u64 = @intCast(@divFloor(ns + 5_000, 10_000));
    var buf: [std.fs.max_path_bytes + 64]u8 = undefined;
    const line = try std.fmt.bufPrint(&buf, "{s} {s}: median {d}.{d:0>2} ms\n", .{ bin, flag, hundredths / 100, hundredths % 100 });
    try Io.File.stdout().writeStreamingAll(io, line);
}
```

- [ ] **Step 4: Add the build step**

In `build.zig`, right after the line `b.step("schema", …).dependOn(&run_schema.step);`, add:

```zig
    // C1 R4: the startup timer of scripts/bench-startup.sh when hyperfine is missing. Built for
    // the host, fast, and installed by this step only: it runs nothing.
    const bench_mod = b.createModule(.{ .root_source_file = b.path("scripts/bench_startup.zig"), .target = b.graph.host, .optimize = .fast });
    const bench_exe = b.addExecutable(.{ .name = "cx-bench-startup", .root_module = bench_mod });
    b.step("bench-startup", "Build the startup timer as zig-out/bin/cx-bench-startup").dependOn(&b.addInstallArtifact(bench_exe, .{}).step);
```

- [ ] **Step 5: Check the program alone**

Run: `rm -f zig-out/bin/cx-bench-startup && zig build bench-startup && ls zig-out/bin/cx-bench-startup`
Expected: exit 0; the path is printed; nothing else ran.
Run: `zig fmt --check scripts/bench_startup.zig`
Expected: exit 0.

- [ ] **Step 6: Rewrite the script**

Replace all of `scripts/bench-startup.sh` with:

```bash
#!/usr/bin/env bash
# Median of `cx --help` and `cx --version` must be <= 5 ms. hyperfine when it is on PATH;
# without it, or with CX_BENCH_TIMER=zig, the Zig timer scripts/bench_startup.zig (C1 R4).
# One retry when a median is over the budget (exit 1); a run that fails (exit 2) is final.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
bin=${1:-zig-out/bin/cx}
timer=hyperfine
if [ "${CX_BENCH_TIMER:-}" = zig ] || ! command -v hyperfine >/dev/null; then timer=zig; fi
echo "startup timer: $timer"
json=$(mktemp); trap 'rm -f "$json"' EXIT
if [ "$timer" = zig ]; then
  # Only builds and installs the timer; it is run directly below, so its exit code is kept
  # (`zig build` turns every non-zero exit of a run step into 1).
  (cd "$root" && zig build bench-startup)
fi
check() {
  if [ "$timer" = zig ]; then
    "$root/zig-out/bin/cx-bench-startup" "$bin"
    return
  fi
  hyperfine --warmup 10 --runs 50 -N --export-json "$json" "$bin --help" "$bin --version" >/dev/null || return 2
  python3 - "$json" <<'EOF'
import json,sys
r=json.load(open(sys.argv[1]))["results"]
# hyperfine 2 (Homebrew) moved the median; hyperfine 1 (Ubuntu) has it on the result.
ms=lambda x: (x["summary"]["time_wall_clock"] if "summary" in x else x)["median"]*1000
bad=[x["command"] for x in r if ms(x)>5.0]
for x in r: print(f"{x['command']}: median {ms(x):.2f} ms")
sys.exit(1 if bad else 0)
EOF
}
set +e
check; code=$?
if [ "$code" -eq 1 ]; then echo "over budget, retrying once"; check; code=$?; fi
exit "$code"
```

- [ ] **Step 7: Run the self-test and the real check**

Run: `bash scripts/tests/bench_selftest.sh`
Expected: `bench self-test OK`, exit 0.
Run: `task build:release && CX_BENCH_TIMER=zig scripts/bench-startup.sh zig-out/bin/cx; echo "exit $?"`
Expected: `startup timer: zig`, then `zig-out/bin/cx --help: median <x.xx> ms` and `zig-out/bin/cx --version: median <x.xx> ms`, then `exit 0`.
Run: `grep -c /tmp/cx-bench.json scripts/bench-startup.sh`
Expected: `0`.

- [ ] **Step 8: Run the self-test in `task bench`**

In `Taskfile.yml`, make the `bench` task's `cmds` read:

```yaml
    cmds:
      - scripts/check-size-budget.sh zig-out/bin/cx
      - scripts/bench-startup.sh zig-out/bin/cx
      - bash scripts/tests/bench_selftest.sh
```

- [ ] **Step 9: Run `task ci` and commit**

Run: `task ci`
Expected: exit 0; the bench step prints `startup timer: …`, two `median` lines and `bench self-test OK`; no "hyperfine not installed" line any more.

```bash
git add scripts/bench_startup.zig scripts/tests/bench_selftest.sh scripts/bench-startup.sh build.zig Taskfile.yml
git commit -m "build(bench): a Zig startup timer when hyperfine is missing; the script never skips, retries only an over-budget run, and uses a mktemp file (C1 R4)

Claude-Session: https://claude.ai/code/session_013kg9L3isTJdk8x68gw6yuv"
```

---

### Task 3: Starting a command in a session of its own

**Implements:** R6

**Files:**
- Create: `src/shared/spawn.zig` — `spawn` (cx's own fork and exec with `setsid`), `forks` (a test counter), the child (`child`, `exec`, `fail`), `startError`, `execveError`, `threadMask`, `readReport`, `reap`, `closeOpen`, `takeEnd`
- Create: `src/shared/spawn_test.zig` — the R6 tests
- Modify: `src/shared/process.zig` — `RunOptions` (new field `new_session`), `Command` (new `pub const Extra`, `spawn` gets a third parameter), `runLimited` (passes `opts.new_session` on), and the seven `Command.spawn` calls in its tests (`EndTest.begin`, `EndTest.race`, the tests "SIGKILL to a group that forks all the time …" and "a full table refuses a command, …")
- Modify: `src/shared/shared.zig` — the `test { … }` block: imports `spawn.zig` and `spawn_test.zig`
- Modify: `src/tools/shell_jobs.zig` — `ShellJobs.startLocked`: `Command.spawn(…, .{})`
- Modify: `src/mcp/stdio.zig` — `Stdio.start` (the `Command.spawn` call, about line 75): `.{}`
- Modify: `src/lsp/client.zig` — the `Command.spawn` call in the client's start (about line 135): `.{}`
- Test: `src/shared/spawn_test.zig`

**Interfaces:**
- Consumes (copied from the source):
  - `std.process.spawn(io: Io, options: SpawnOptions) SpawnError!Child`; `SpawnOptions` fields `exe: ReplaceOptions.Exe = .detect`, `argv`, `cwd: Child.Cwd = .inherit` (`inherit`, `dir: Io.Dir`, `path: []const u8`), `environ_map: ?*const Environ.Map`, `expand_arg0`, `progress_node`, `stdin`/`stdout`/`stderr: StdIo` (`inherit`, `file: File`, `ignore`, `pipe`, `close`), `inherit_dirs`, `inherit_files`, `uid`, `gid`, `pgid`, `start_suspended`.
  - `std.process.Child` fields: `id: ?Id`, `thread_handle: void` (POSIX), `stdin: ?File`, `stdout: ?File`, `stderr: ?File`, `resource_usage_statistics = .{}`, `request_resource_usage_statistics: bool`.
  - `Environ.Map.createPosixBlock(map, gpa, options: CreatePosixBlockOptions) Allocator.Error!PosixBlock` (`PosixBlock.slice: [:null]const ?[*:0]const u8`); `Environ.Map.get`.
  - `std.Io.Threaded.pipe2(flags: posix.O) PipeError![2]posix.fd_t`, `std.Io.Threaded.closeFd(fd: posix.fd_t) void`, `std.Io.Threaded.default_PATH = "/usr/local/bin:/bin:/usr/bin"`.
  - `std.Io.Dir.openFileAbsolute(io, absolute_path, options) File.OpenError!File`.
  - `posix.system.fork/setsid/chdir/fchdir/dup2/close/execve/read/write/waitpid/sigaction` (Linux: `std.os.linux`, no libc; macOS: `std.c`), `posix.errno`, `posix.unexpectedErrno(err: E) UnexpectedError`, `posix.sigfillset() sigset_t`, `posix.sigemptyset() sigset_t`, `posix.SIG.{BLOCK,SETMASK,DFL,KILL,STOP}`, `posix.NSIG`, `posix.PATH_MAX`; `std.os.linux.sigprocmask(flags: u32, set: ?*const sigset_t, oldset: ?*sigset_t) usize`, `std.os.linux.exit_group(status: i32) noreturn`, `std.os.linux.getsid(pid) usize`, `std.os.linux.getpgid(pid) usize`; `std.c.pthread_sigmask(how: c_int, set: *const sigset_t, oldset: *sigset_t) c_int`, `std.c._exit(code: c_int) noreturn`.
  - `src/shared/process.zig`: `pub fn spawn(io: Io, options: std.process.SpawnOptions) !Command` (today), `pub fn signal(c: *const Command, sig: posix.SIG) void`, `pub fn waitExit(c: *const Command) Child.Term`, `pub fn reap(c: *Command, io: Io) void`, `pub fn run(gpa, io, opts: RunOptions) !RunResult`, `pub fn runSplit(gpa, io, opts: RunOptions, caps: SplitCaps) !SplitResult`, `pub var table_limit: usize`, `pub const max_groups = 512`.
- Produces:
  - `shared.process.Command.Extra = struct { new_session: bool = false }`.
  - `shared.process.Command.spawn(io: Io, options: std.process.SpawnOptions, extra: Command.Extra) !Command` — every caller passes `.{}` until Task 4.
  - `shared.process.RunOptions.new_session: bool = false`, passed on by `run` and `runSplit`.
  - `src/shared/spawn.zig` (internal to `shared`): `pub fn spawn(io: Io, options: std.process.SpawnOptions) std.process.SpawnError!std.process.Child` (needs `environ_map`, `pgid` ignored: `setsid` makes the child its group's and session's leader); `pub var forks: std.atomic.Value(usize)`.

- [ ] **Step 1: Write the failing tests**

Create `src/shared/spawn_test.zig`:

```zig
//! C1 R6: `Command.spawn` with `new_session`, and `run`/`runSplit` with it.
const std = @import("std");
const builtin = @import("builtin");
const posix = std.posix;
const process = @import("process.zig");
const spawn = @import("spawn.zig");
const Command = process.Command;
const Child = std.process.Child;

const io = std.testing.io;
const gpa = std.testing.allocator;
const new: Command.Extra = .{ .new_session = true };

const darwin = struct {
    extern "c" fn getsid(pid: posix.pid_t) posix.pid_t;
    extern "c" fn getpgid(pid: posix.pid_t) posix.pid_t;
};

fn sessionOf(pid: posix.pid_t) posix.pid_t {
    return if (builtin.os.tag == .linux) @intCast(std.os.linux.getsid(pid)) else darwin.getsid(pid);
}

fn groupOf(pid: posix.pid_t) posix.pid_t {
    return if (builtin.os.tag == .linux) @intCast(std.os.linux.getpgid(pid)) else darwin.getpgid(pid);
}

fn testEnv() !std.process.Environ.Map {
    var env: std.process.Environ.Map = .init(gpa);
    errdefer env.deinit();
    try env.put("PATH", "/usr/bin:/bin");
    return env;
}

/// Waits up to 2 s for `pid` to be gone; a killed process can stay a zombie for a moment.
fn expectGone(pid: posix.pid_t) !void {
    for (0..100) |_| {
        posix.kill(pid, @fromBackingInt(@intCast(0))) catch |err| switch (err) {
            error.ProcessNotFound => return,
            else => |e| return e,
        };
        try io.sleep(.fromMilliseconds(20), .awake);
    }
    return error.ProcessStillRunning;
}

fn firstLinePid(output: []const u8) !posix.pid_t {
    return std.fmt.parseInt(posix.pid_t, std.mem.sliceTo(output, '\n'), 10);
}

/// The pid in `dir/name`, once a whole line is there.
fn waitPid(dir: std.Io.Dir, name: []const u8) !posix.pid_t {
    var buf: [32]u8 = undefined;
    for (0..250) |_| {
        if (dir.readFile(io, name, &buf)) |got| {
            if (std.mem.indexOfScalar(u8, got, '\n')) |end| return std.fmt.parseInt(posix.pid_t, got[0..end], 10);
        } else |_| {}
        try io.sleep(.fromMilliseconds(20), .awake);
    }
    return error.NoPidFile;
}

fn sleeper(env: *const std.process.Environ.Map) std.process.SpawnOptions {
    return .{ .argv = &.{ "/bin/sleep", "30" }, .environ_map = env, .pgid = 0 };
}

test "C1 R6: with new_session the command leads a session and a group of its own; without, it stays in cx's session" {
    var env = try testEnv();
    defer env.deinit();
    var c = try Command.spawn(io, sleeper(&env), new);
    defer {
        c.signal(.KILL);
        c.reap(io);
    }
    try std.testing.expectEqual(c.pid, sessionOf(c.pid));
    try std.testing.expectEqual(c.pid, groupOf(c.pid));
    var old = try Command.spawn(io, sleeper(&env), .{});
    defer {
        old.signal(.KILL);
        old.reap(io);
    }
    try std.testing.expectEqual(sessionOf(0), sessionOf(old.pid));
    try std.testing.expectEqual(old.pid, groupOf(old.pid));
}

test "C1 R6: run and runSplit pass new_session on; the child has AI_AGENT=cx, the cwd and its exit code" {
    var env = try testEnv();
    defer env.deinit();
    const before = spawn.forks.load(.monotonic);
    const r = try process.run(gpa, io, .{ .argv = &.{ "/bin/sh", "-c", "echo $AI_AGENT; pwd; exit 3" }, .cwd = "/", .env = &env, .new_session = true });
    defer gpa.free(r.output);
    try std.testing.expectEqual(@as(?u8, 3), r.exit_code);
    try std.testing.expectEqualStrings("cx\n/\n", r.output);
    const s = try process.runSplit(gpa, io, .{ .argv = &.{ "/bin/sh", "-c", "echo $AI_AGENT" }, .env = &env, .new_session = true }, .{});
    defer s.deinit(gpa);
    try std.testing.expectEqualStrings("cx\n", s.stdout);
    try std.testing.expectEqual(before + 2, spawn.forks.load(.monotonic));
    // Without the option, std starts the command.
    const plain = try process.run(gpa, io, .{ .argv = &.{ "/bin/sh", "-c", "exit 0" }, .env = &env });
    defer gpa.free(plain.output);
    try std.testing.expectEqual(before + 2, spawn.forks.load(.monotonic));
}

test "C1 R6: signal reaches a grandchild in the new group, and a .dir cwd applies" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var env = try testEnv();
    defer env.deinit();
    var c = try Command.spawn(io, .{
        .argv = &.{ "/bin/sh", "-c", "sleep 30 & echo $! > grandchild; wait" },
        .cwd = .{ .dir = tmp.dir },
        .environ_map = &env,
        .pgid = 0,
    }, new);
    var reaped = false;
    defer if (!reaped) {
        c.signal(.KILL);
        c.reap(io);
    };
    // The file is in the folder given as a handle.
    const grandchild = try waitPid(tmp.dir, "grandchild");
    c.signal(.TERM);
    try std.testing.expectEqual(Child.Term{ .signal = .TERM }, c.waitExit());
    c.reap(io);
    reaped = true;
    try expectGone(grandchild);
}

test "C1 R6: with new_session a timed-out run and a cancelled runSplit end the whole group" {
    var env = try testEnv();
    defer env.deinit();
    const timed = try process.run(gpa, io, .{ .argv = &.{ "/bin/sh", "-c", "sleep 30 & echo $!; wait" }, .env = &env, .timeout_ms = 300, .new_session = true });
    defer gpa.free(timed.output);
    try std.testing.expect(timed.timed_out and timed.signaled);
    try expectGone(try firstLinePid(timed.output));

    var cancel = std.atomic.Value(bool).init(false);
    const Flip = struct {
        fn go(c: *std.atomic.Value(bool), i: std.Io) void {
            i.sleep(.fromMilliseconds(300), .awake) catch {};
            c.store(true, .release);
        }
    };
    var fut = try io.concurrent(Flip.go, .{ &cancel, io });
    defer fut.cancel(io);
    const start = std.Io.Timestamp.now(io, .awake).toMilliseconds();
    const stopped = try process.runSplit(gpa, io, .{ .argv = &.{ "/bin/sh", "-c", "trap '' TERM; sleep 30 & echo $!; wait" }, .env = &env, .cancel = &cancel, .kill_grace_ms = 100, .new_session = true }, .{});
    defer stopped.deinit(gpa);
    try std.testing.expect(stopped.cancelled and !stopped.timed_out);
    try std.testing.expect(std.Io.Timestamp.now(io, .awake).toMilliseconds() - start < 1500);
    try expectGone(try firstLinePid(stopped.stdout));
}

fn onInt(_: posix.SIG) callconv(.c) void {}

test "C1 R6: the child starts with default signal actions and an empty mask, whatever the parent has" {
    var env = try testEnv();
    defer env.deinit();
    const opts: std.process.SpawnOptions = .{ .argv = &.{ "/bin/sh", "-c", "kill -INT $$; exit 0" }, .environ_map = &env, .pgid = 0 };
    var saved: posix.Sigaction = undefined;
    const handler: posix.Sigaction = .{ .handler = .{ .handler = onInt }, .mask = posix.sigemptyset(), .flags = 0 };
    posix.sigaction(.INT, &handler, &saved);
    defer posix.sigaction(.INT, &saved, null);
    var int_only = posix.sigemptyset();
    posix.sigaddset(&int_only, .INT);
    var old_mask: posix.sigset_t = undefined;
    posix.sigprocmask(posix.SIG.BLOCK, &int_only, &old_mask);
    defer posix.sigprocmask(posix.SIG.SETMASK, &old_mask, null);
    // A handler here, and INT blocked: the shell must still die of its own INT.
    var c = try Command.spawn(io, opts, new);
    try std.testing.expectEqual(Child.Term{ .signal = .INT }, c.waitExit());
    c.reap(io);
    // INT ignored here: a shell that started with it ignored could never take it.
    const ignore: posix.Sigaction = .{ .handler = .{ .handler = posix.SIG.IGN }, .mask = posix.sigemptyset(), .flags = 0 };
    posix.sigaction(.INT, &ignore, null);
    var d = try Command.spawn(io, opts, new);
    try std.testing.expectEqual(Child.Term{ .signal = .INT }, d.waitExit());
    d.reap(io);
}

test "C1 R6: a missing program and a file that cannot run give the errors std gives, with or without new_session" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var env = try testEnv();
    defer env.deinit();
    try tmp.dir.writeFile(io, .{ .sub_path = "plain", .data = "#!/bin/sh\nexit 0\n" });
    const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(base);
    const plain = try std.fs.path.join(gpa, &.{ base, "plain" });
    defer gpa.free(plain);
    for ([_]Command.Extra{ .{}, new }) |extra| {
        const Case = struct { argv0: []const u8, want: anyerror };
        for ([_]Case{
            .{ .argv0 = "/nonexistent-cx-c1/prog", .want = error.FileNotFound },
            .{ .argv0 = "no-such-program-cx-c1", .want = error.FileNotFound },
            .{ .argv0 = plain, .want = error.AccessDenied },
        }) |case| {
            errdefer std.debug.print("{s}, new_session {}\n", .{ case.argv0, extra.new_session });
            try std.testing.expectError(case.want, Command.spawn(io, .{ .argv = &.{case.argv0}, .environ_map = &env, .pgid = 0 }, extra));
        }
    }
}

test "C1 R6: a full table refuses a command before any fork, and a failed start frees its place" {
    var env = try testEnv();
    defer env.deinit();
    process.table_limit = 1;
    defer process.table_limit = process.max_groups;
    try std.testing.expectError(error.FileNotFound, Command.spawn(io, .{ .argv = &.{"/nonexistent-cx-c1/prog"}, .environ_map = &env, .pgid = 0 }, new));
    var c = try Command.spawn(io, sleeper(&env), new);
    defer {
        c.signal(.KILL);
        c.reap(io);
    }
    const before = spawn.forks.load(.monotonic);
    try std.testing.expectError(error.TooManyCommands, Command.spawn(io, sleeper(&env), new));
    try std.testing.expectEqual(before, spawn.forks.load(.monotonic));
}

test "C1 R6: spawn leaves the calling thread's signal mask as it was, after a start and after a failed one" {
    var env = try testEnv();
    defer env.deinit();
    var usr1 = posix.sigemptyset();
    posix.sigaddset(&usr1, .USR1);
    var old_mask: posix.sigset_t = undefined;
    posix.sigprocmask(posix.SIG.BLOCK, &usr1, &old_mask);
    defer posix.sigprocmask(posix.SIG.SETMASK, &old_mask, null);
    var before: posix.sigset_t = undefined;
    posix.sigprocmask(posix.SIG.BLOCK, null, &before);
    var c = try Command.spawn(io, sleeper(&env), new);
    defer {
        c.signal(.KILL);
        c.reap(io);
    }
    try std.testing.expectError(error.FileNotFound, Command.spawn(io, .{ .argv = &.{"/nonexistent-cx-c1/prog"}, .environ_map = &env, .pgid = 0 }, new));
    var after: posix.sigset_t = undefined;
    posix.sigprocmask(posix.SIG.BLOCK, null, &after);
    try std.testing.expect(std.mem.eql(u8, std.mem.asBytes(&before), std.mem.asBytes(&after)));
}
```

In `src/shared/shared.zig`, add two lines to the `test { … }` block, after `_ = @import("process.zig");`:

```zig
    _ = @import("spawn.zig");
    _ = @import("spawn_test.zig");
```

- [ ] **Step 2: Run them to see them fail**

Run: `zig build test -Dtest-filter="C1 R6" --summary failures`
Expected: FAIL to compile: `spawn.zig` is not found (`unable to load 'src/shared/spawn.zig'`); once it exists, `struct 'process.Command' has no member named 'Extra'`.

- [ ] **Step 3: Write `src/shared/spawn.zig`**

Decision (against the spec's Design step 1, "copy `PATH` from the environment std uses for spawning"): `spawn.zig` searches the `PATH` of `options.environ_map`, else `Io.Threaded.default_PATH`. std keeps the process environment in `Io.Threaded`'s own state (`t.environ.string.PATH`, `Io/Threaded.zig` around line 15459), which is reachable neither through `Io` nor through `Command.spawn(io, options, extra)`, and R6 fixes that signature. The two differ only when a caller replaces `PATH` in its map. The only `new_session` callers are the `shell` tool and background jobs (Task 4). The shell tool's git environment (`gitEnv`) does replace `PATH`, but their `argv[0]` is always absolute: `shellPath` returns `$SHELL` when absolute, else `/bin/sh`. So a bare name resolves the same with and without `new_session` for every caller in this plan. When the parts are joined, add this sentence to the spec's Design step 1: "`shared/spawn.zig` takes `PATH` from `environ_map` (else std's default), because `shared.process` cannot see the process environment that std uses; every `new_session` caller starts an absolute `argv[0]`."


Create `src/shared/spawn.zig`:

```zig
//! C1 R6 (D4): starts a command in a session of its own (`setsid`), so it has no controlling
//! terminal: a program in it that opens `/dev/tty` gets ENXIO at once. `std.process.spawn`
//! cannot call `setsid`, so this is cx's own fork and exec, one path for macOS and Linux.
//!
//! Before the fork everything is made: argv, envp, the cwd path, the pipes, `/dev/null` and the
//! error pipe, all close-on-exec. Every signal is blocked on the calling thread across the fork
//! (cx's handlers end every command, `process.endNow`), so the child cannot run one before it
//! has set every catchable signal to its default and emptied its mask. The child then makes only
//! system calls: `setsid`, `chdir` or `fchdir`, `dup2`, `execve` (with its own `PATH` search in
//! a stack buffer). On a failure it writes its errno and step to the error pipe and `_exit(127)`.
//! The parent reads that pipe until its end: bytes mean the start failed (the child is reaped
//! and its errno mapped as `std.process.spawn` maps it); the end means `execve` succeeded.
//! `fork`, not `vfork`: the parent's stack is never shared.
const std = @import("std");
const builtin = @import("builtin");
const posix = std.posix;
const linux = std.os.linux;
const Io = std.Io;
const Threaded = Io.Threaded;
const Child = std.process.Child;
const SpawnError = std.process.SpawnError;

/// The child's step that failed, written to the error pipe after its errno.
const Step = enum(u32) { setsid, chdir, fchdir, dup2, execve };

/// What the child does with one of its standard streams.
const Stdio = union(enum) { keep, close, dup: posix.fd_t };

const Cwd = union(enum) { inherit, path: [*:0]const u8, dir: posix.fd_t };

/// Everything the child uses, made before the fork.
const Plan = struct {
    argv: [*:null]const ?[*:0]const u8,
    envp: [*:null]const ?[*:0]const u8,
    /// Where a command name without a `/` is looked for.
    path_env: []const u8,
    cwd: Cwd,
    stdio: [3]Stdio,
    default_action: posix.Sigaction,
    no_signals: posix.sigset_t,
    /// The error pipe's write end.
    report: posix.fd_t,
};

/// Tests: how many times `spawn` called `fork`.
pub var forks: std.atomic.Value(usize) = .init(0);

const no_pipe: [2]posix.fd_t = .{ -1, -1 };

/// `std.process.spawn` for `shared.process.Command` with `new_session`: the same `Child`, the
/// same errors. Needs `options.environ_map`; `options.pgid` is not used (`setsid` makes the
/// child the leader of its group and its session). The `PATH` of `environ_map` (else std's
/// default) is searched for a name without a `/`.
pub fn spawn(io: Io, options: std.process.SpawnOptions) SpawnError!Child {
    // Only what `shared.process` uses.
    std.debug.assert(options.exe == .detect and options.expand_arg0 == .no_expand);
    std.debug.assert(options.progress_node.index == .none and !options.start_suspended);
    std.debug.assert(options.inherit_dirs.len == 0 and options.inherit_files.len == 0);
    std.debug.assert(options.uid == null and options.gid == null);
    std.debug.assert(options.argv.len > 0);
    const env = options.environ_map.?;

    // Freed when `spawn` returns; the child uses its copy until `execve`. As std, which
    // allocates these from its own allocator.
    var arena_state: std.heap.ArenaAllocator = .init(std.heap.page_allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const argv = try arena.allocSentinel(?[*:0]const u8, options.argv.len, null);
    for (options.argv, argv) |arg, *out| out.* = (try arena.dupeSentinel(u8, arg, 0)).ptr;
    const envp = try env.createPosixBlock(arena, .{});
    const cwd: Cwd = switch (options.cwd) {
        .inherit => .inherit,
        .path => |path| .{ .path = (try arena.dupeZ(u8, path)).ptr },
        .dir => |d| .{ .dir = d.handle },
    };

    const kinds = [3]std.process.SpawnOptions.StdIo{ options.stdin, options.stdout, options.stderr };
    // Both ends of each pipe; what is still open when `spawn` returns is closed.
    var pipes: [3][2]posix.fd_t = .{ no_pipe, no_pipe, no_pipe };
    defer for (&pipes) |*p| {
        closeOpen(&p[0]);
        closeOpen(&p[1]);
    };
    for (kinds, &pipes) |k, *p| if (k == .pipe) {
        p.* = try Threaded.pipe2(.{ .CLOEXEC = true });
    };
    const null_file: ?Io.File = for (kinds) |k| {
        if (k == .ignore) break try Io.Dir.openFileAbsolute(io, "/dev/null", .{ .mode = .read_write });
    } else null;
    defer if (null_file) |f| f.close(io);
    var stdio: [3]Stdio = undefined;
    for (kinds, pipes, &stdio, 0..) |k, p, *s, i| s.* = switch (k) {
        .inherit => .keep,
        .close => .close,
        .ignore => .{ .dup = null_file.?.handle },
        .file => |f| .{ .dup = f.handle },
        // The child reads stdin's read end and writes the others' write ends.
        .pipe => .{ .dup = if (i == 0) p[0] else p[1] },
    };
    var report = try Threaded.pipe2(.{ .CLOEXEC = true });
    defer closeOpen(&report[0]);
    defer closeOpen(&report[1]);

    const plan: Plan = .{
        .argv = argv.ptr,
        .envp = envp.slice.ptr,
        .path_env = env.get("PATH") orelse Threaded.default_PATH,
        .cwd = cwd,
        .stdio = stdio,
        .default_action = .{ .handler = .{ .handler = posix.SIG.DFL }, .mask = posix.sigemptyset(), .flags = 0 },
        .no_signals = posix.sigemptyset(),
        .report = report[1],
    };

    const all_signals = posix.sigfillset();
    var saved: posix.sigset_t = undefined;
    threadMask(posix.SIG.BLOCK, &all_signals, &saved);
    if (builtin.is_test) _ = forks.fetchAdd(1, .monotonic);
    const rc = posix.system.fork();
    if (rc == 0) child(&plan);
    // The parent, also when `fork` failed.
    var ignored: posix.sigset_t = undefined;
    threadMask(posix.SIG.SETMASK, &saved, &ignored);
    switch (posix.errno(rc)) {
        .SUCCESS => {},
        .AGAIN, .NOMEM => return error.SystemResources,
        .NOSYS => return error.OperationUnsupported,
        else => |e| return posix.unexpectedErrno(e),
    }
    const pid: posix.pid_t = @intCast(rc);
    // Only the child holds the write end now, so its `execve` or `_exit` ends the pipe.
    closeOpen(&report[1]);
    closeOpen(&pipes[0][0]);
    closeOpen(&pipes[1][1]);
    closeOpen(&pipes[2][1]);
    var msg: [8]u8 = undefined;
    const got = readReport(report[0], &msg);
    if (got > 0) {
        reap(pid);
        if (got < msg.len) return error.Unexpected;
        const step = std.mem.readInt(u32, msg[4..8], .little);
        if (step > @backingInt(Step.execve)) return error.Unexpected;
        const e: posix.E = @fromBackingInt(@intCast(std.mem.readInt(u32, msg[0..4], .little)));
        return startError(@fromBackingInt(step), e);
    }
    return .{
        .id = pid,
        .thread_handle = {},
        .stdin = takeEnd(&pipes[0][1]),
        .stdout = takeEnd(&pipes[1][0]),
        .stderr = takeEnd(&pipes[2][0]),
        .request_resource_usage_statistics = false,
    };
}

/// The calling thread's signal mask: `rt_sigprocmask` on Linux (per thread, no libc),
/// `pthread_sigmask` with libc (macOS), where `sigprocmask` in a threaded process is unspecified.
fn threadMask(comptime how: comptime_int, set: *const posix.sigset_t, old: *posix.sigset_t) void {
    if (builtin.link_libc) _ = std.c.pthread_sigmask(how, set, old) else _ = linux.sigprocmask(how, set, old);
}

/// The child, from `fork` to `execve`: system calls only, nothing allocated, no lock taken.
fn child(plan: *const Plan) noreturn {
    // Every signal is blocked (the parent blocked them for the fork), so no cx handler runs
    // before every catchable one is back to its default.
    var sig: u32 = 1;
    while (sig < posix.NSIG) : (sig += 1) {
        if (sig == @backingInt(posix.SIG.KILL) or sig == @backingInt(posix.SIG.STOP)) continue;
        _ = posix.system.sigaction(@fromBackingInt(sig), &plan.default_action, null);
    }
    var ignored: posix.sigset_t = undefined;
    threadMask(posix.SIG.SETMASK, &plan.no_signals, &ignored);
    check(plan.report, .setsid, posix.system.setsid());
    // Before the `dup2`s: a `.dir` handle can be 0, 1 or 2.
    switch (plan.cwd) {
        .inherit => {},
        .path => |path| check(plan.report, .chdir, posix.system.chdir(path)),
        .dir => |fd| check(plan.report, .fchdir, posix.system.fchdir(fd)),
    }
    for (plan.stdio, 0..) |s, i| {
        const to: posix.fd_t = @intCast(i);
        switch (s) {
            .keep => {},
            .close => _ = posix.system.close(to),
            .dup => |from| while (true) {
                const e = posix.errno(posix.system.dup2(from, to));
                switch (e) {
                    .SUCCESS => break,
                    .BUSY, .INTR => {},
                    else => fail(plan.report, .dup2, e),
                }
            },
        }
    }
    exec(plan);
}

fn check(report: posix.fd_t, step: Step, rc: anytype) void {
    const e = posix.errno(rc);
    if (e != .SUCCESS) fail(report, step, e);
}

/// `argv[0]` by std's `.detect` rule: with a `/` it is a path; else each folder of `PATH` in
/// turn, keeping EACCES over ENOENT and ENOTDIR as std's `posixExec` does; any other error
/// ends the search.
fn exec(plan: *const Plan) noreturn {
    const name = std.mem.span(plan.argv[0].?);
    if (std.mem.indexOfScalar(u8, name, '/') != null)
        fail(plan.report, .execve, posix.errno(posix.system.execve(plan.argv[0].?, plan.argv, plan.envp)));
    var buf: [posix.PATH_MAX]u8 = undefined;
    var kept: posix.E = .NOENT;
    var it = std.mem.tokenizeScalar(u8, plan.path_env, ':');
    while (it.next()) |dir| {
        const len = dir.len + 1 + name.len;
        if (len + 1 > buf.len) fail(plan.report, .execve, .NAMETOOLONG);
        @memcpy(buf[0..dir.len], dir);
        buf[dir.len] = '/';
        @memcpy(buf[dir.len + 1 ..][0..name.len], name);
        buf[len] = 0;
        const e = posix.errno(posix.system.execve(buf[0..len :0].ptr, plan.argv, plan.envp));
        switch (e) {
            .ACCES => kept = .ACCES,
            .NOENT, .NOTDIR => if (kept != .ACCES) {
                kept = e;
            },
            else => fail(plan.report, .execve, e),
        }
    }
    fail(plan.report, .execve, kept);
}

/// Writes the errno and the step to the error pipe and ends the child with 127.
fn fail(report: posix.fd_t, step: Step, e: posix.E) noreturn {
    var msg: [8]u8 = undefined;
    std.mem.writeInt(u32, msg[0..4], @backingInt(e), .little);
    std.mem.writeInt(u32, msg[4..8], @backingInt(step), .little);
    _ = posix.system.write(report, &msg, msg.len);
    if (builtin.link_libc) std.c._exit(127) else linux.exit_group(127);
}

/// Reads the child's report until it is whole or the pipe ends; the bytes read. A read error
/// counts as the end: as std, the child is then taken to be running.
fn readReport(fd: posix.fd_t, buf: *[8]u8) usize {
    var n: usize = 0;
    while (n < buf.len) {
        const rc = posix.system.read(fd, buf[n..].ptr, buf.len - n);
        switch (posix.errno(rc)) {
            .SUCCESS => {
                if (rc == 0) break;
                n += @intCast(rc);
            },
            .INTR => {},
            else => break,
        }
    }
    return n;
}

/// Waits for a child that failed to start, so it is no zombie.
fn reap(pid: posix.pid_t) void {
    while (true) {
        var status: if (builtin.os.tag == .linux) i32 else c_int = 0;
        if (posix.errno(posix.system.waitpid(pid, &status, 0)) != .INTR) return;
    }
}

/// The errors `std.process.spawn` gives for the same errno at the same step.
fn startError(step: Step, e: posix.E) SpawnError {
    return switch (step) {
        .setsid => switch (e) {
            .PERM => error.PermissionDenied,
            else => error.Unexpected,
        },
        .chdir => switch (e) {
            .ACCES => error.AccessDenied,
            .IO => error.FileSystem,
            .LOOP => error.SymLinkLoop,
            .NAMETOOLONG => error.NameTooLong,
            .NOENT => error.FileNotFound,
            .NOMEM => error.SystemResources,
            .NOTDIR => error.NotDir,
            .ILSEQ => error.BadPathName,
            else => error.Unexpected,
        },
        .fchdir => switch (e) {
            .ACCES => error.AccessDenied,
            .NOTDIR => error.NotDir,
            .IO => error.FileSystem,
            else => error.Unexpected,
        },
        .dup2 => switch (e) {
            .MFILE => error.ProcessFdQuotaExceeded,
            .NOMEM => error.SystemResources,
            else => error.Unexpected,
        },
        .execve => execveError(e),
    };
}

/// std's `posixExecveat` switch (`Io/Threaded.zig`).
fn execveError(e: posix.E) SpawnError {
    return switch (e) {
        .@"2BIG", .NOMEM => error.SystemResources,
        .MFILE => error.ProcessFdQuotaExceeded,
        .NAMETOOLONG => error.NameTooLong,
        .NFILE => error.SystemFdQuotaExceeded,
        .ACCES => error.AccessDenied,
        .PERM => error.PermissionDenied,
        .INVAL, .NOEXEC => error.InvalidExe,
        .IO, .LOOP => error.FileSystem,
        .ISDIR => error.IsDir,
        .NOENT => error.FileNotFound,
        .NOTDIR => error.NotDir,
        .TXTBSY => error.FileBusy,
        else => switch (builtin.os.tag) {
            .linux => switch (e) {
                .LIBBAD => error.InvalidExe,
                else => error.Unexpected,
            },
            .macos => switch (e) {
                .BADEXEC, .BADARCH => error.InvalidExe,
                else => error.Unexpected,
            },
            else => error.Unexpected,
        },
    };
}

fn closeOpen(fd: *posix.fd_t) void {
    if (fd.* < 0) return;
    Threaded.closeFd(fd.*);
    fd.* = -1;
}

/// The parent's end of a pipe, for the `Child`; the pipe is no longer closed by `spawn`.
fn takeEnd(fd: *posix.fd_t) ?Io.File {
    if (fd.* < 0) return null;
    defer fd.* = -1;
    return .{ .handle = fd.*, .flags = .{ .nonblocking = false } };
}
```

- [ ] **Step 4: Give `Command.spawn` and `RunOptions` the option**

In `src/shared/process.zig`, add after `const Tail = @import("tail.zig").Tail;`:

```zig
const session = @import("spawn.zig");
```

In `RunOptions`, after the field `stdin_bytes`, add:

```zig
    /// C1 R6: start the command in a session of its own, with no controlling terminal
    /// (`Command.Extra.new_session`). For the commands the model runs.
    new_session: bool = false,
```

In `Command`, replace the doc comment and the first line of `spawn`, and its `std.process.spawn` line, so that `Extra` and `spawn` read:

```zig
    /// C1 R6: how a command starts, beyond `std.process.SpawnOptions`.
    pub const Extra = struct {
        /// In a session of its own (`setsid`, `spawn.zig`): it has no controlling terminal, and
        /// its pid is its group's and its session's id. Else `std.process.spawn` starts it.
        new_session: bool = false,
    };

    /// `options.pgid` must be 0.
    pub fn spawn(io: Io, options: std.process.SpawnOptions, extra: Extra) !Command {
        std.debug.assert(options.pgid.? == 0);
        const group = for (groups[0..@min(table_limit, max_groups)]) |*g| {
            if (g.cmpxchgStrong(free, reserved, .seq_cst, .monotonic) == null) break g;
        } else return error.TooManyCommands;
        errdefer group.store(free, .seq_cst);
        _ = starting.fetchAdd(1, .seq_cst);
        defer started();
        if (closing.load(.seq_cst)) return error.Closing;
        const child = if (extra.new_session) try session.spawn(io, options) else try std.process.spawn(io, options);
        if (builtin.is_test) if (test_started) |f| f(child.id.?);
        group.store(child.id.?, .seq_cst);
        return .{ .child = child, .pid = child.id.?, .group = group };
    }
```

In `runLimited`, make the `Command.spawn` call end with the third argument:

```zig
    var cmd = try Command.spawn(io, .{
        .argv = opts.argv,
        .cwd = if (opts.cwd) |c| .{ .path = c } else .inherit,
        .environ_map = &env,
        .stdin = if (opts.stdin_bytes != null) .pipe else .ignore,
        .stdout = .pipe,
        .stderr = .pipe,
        .pgid = 0,
    }, .{ .new_session = opts.new_session });
```

In the tests of `process.zig`, give each of the seven `Command.spawn(io, X)` calls a third argument `.{}`, leaving `X` as it is:
- `EndTest.begin`: `Command.spawn(io, .{ .argv = &.{ "/bin/sh", "-c", "trap '' TERM HUP INT; sleep 30 & wait" }, .pgid = 0 }, .{})`
- `EndTest.race`: `Command.spawn(io, .{ .argv = &.{ "/bin/sleep", "30" }, .pgid = 0 }, .{})`
- "SIGKILL to a group that forks all the time …": `Command.spawn(io, .{ .argv = &.{ "/bin/sh", "-c", "while :; do sleep 60 & done" }, .pgid = 0 }, .{})`
- "a full table refuses a command, …": the four calls become `Command.spawn(io, .{ .argv = &.{ "/bin/sleep", "30" }, .pgid = 0 }, .{})` (twice), `Command.spawn(io, more, .{})` (twice).

- [ ] **Step 5: Pass `.{}` at the other callers**

In `src/tools/shell_jobs.zig`, `startLocked`, the call becomes (Task 4 turns it to `new_session`):

```zig
        const spawned = shared.process.Command.spawn(io, .{
            .argv = command,
            .cwd = .{ .path = cwd },
            .environ_map = &child_env,
            .stdin = .ignore,
            .stdout = .{ .file = pipe_w },
            .stderr = .{ .file = pipe_w },
            .pgid = 0,
        }, .{});
```

In `src/mcp/stdio.zig`, the `Command.spawn` call ends `.pgid = 0,\n        }, .{});` instead of `.pgid = 0,\n        });`. In `src/lsp/client.zig`, the same at its `Command.spawn` call. (MCP servers and language servers keep cx's session: R7.)

- [ ] **Step 6: Run the tests to see them pass**

Run: `zig build test -Dtest-filter="C1 R6" --summary failures`
Expected: PASS (8 tests).
Run: `zig build test -Dtest-filter="R4: " --summary failures`
Expected: PASS (`endNow` and `killAll` still end every command).
Run: `zig build test -Dtest-filter="a full table refuses a command" --summary failures`
Expected: PASS.

- [ ] **Step 7: Check the sizes and the other targets**

Run: `wc -l src/shared/process.zig src/shared/spawn.zig src/shared/spawn_test.zig`
Expected: about 1,293, 330 and 240; none over 1,400.
Run: `zig build -Dtarget=x86_64-linux && zig build -Dtarget=aarch64-linux`
Expected: exit 0: the Linux path of `spawn.zig` (`linux.sigprocmask`, `linux.exit_group`, no libc) compiles; `zig-out/bin/cx` is then a Linux binary, so run `zig build` again before anything else. The tests' Linux path (`linux.getsid`, `linux.getpgid`) runs in CI's two Linux jobs.

- [ ] **Step 8: Run `task ci` and commit**

Run: `task ci`
Expected: exit 0.

```bash
git add src/shared/spawn.zig src/shared/spawn_test.zig src/shared/process.zig src/shared/shared.zig src/tools/shell_jobs.zig src/mcp/stdio.zig src/lsp/client.zig
git commit -m "feat(process): Command.spawn and run can start a command in a session of its own: cx's fork, setsid and exec with signals blocked across the fork and reset in the child (C1 R6)

Claude-Session: https://claude.ai/code/session_013kg9L3isTJdk8x68gw6yuv"
```

---

### Task 4: The model's commands have no terminal

**Implements:** R7

**Files:**
- Modify: `src/tools/shell_tool.zig` — the tool's run function, the `shared.process.run` call (about line 92): `.new_session = true`
- Modify: `src/tools/shell_jobs.zig` — `ShellJobs.startLocked`: `.{ .new_session = true }`
- Modify: `tests/e2e/term.zig` — `Term`: new `startControlling`; new file-level `execControlled`; `const pty_mod = @import("pty");`
- Modify: `tests/e2e/permissions.zig` — new `tty_probe`, `hook_probe`, `waitJobLog`, and two tests at the end
- Modify: `docs/permissions.md` — new section "## Commands have no terminal" before "## Web pages"
- Test: `tests/e2e/permissions.zig`

**Interfaces:**
- Consumes:
  - From Task 3: `shared.process.RunOptions.new_session: bool = false`; `shared.process.Command.spawn(io: Io, options: std.process.SpawnOptions, extra: Command.Extra) !Command` with `Command.Extra = struct { new_session: bool = false }`.
  - `tests/e2e/pty.zig`: `pub fn fork(comptime child: anytype, args: anytype) !posix.pid_t` (runs `child(args)` in a forked process; exit 0, or 99 when it returned an error), `pub fn takeTerminal(p: Pty) !posix.fd_t` (`setsid`, `TIOCSCTTY` on `p.slave`, opens `/dev/tty`), `Pty.open(cols, rows) !Pty`, `Pty.slave`, `Pty.close`.
  - `tests/e2e/harness.zig`: `Project.init`, `Project.env` (`std.process.Environ.Map`), `Project.bin`, `Project.repo`, `Project.arena`, `Project.io`, `Project.readFile(p, rel) ![]u8`, `Project.sessionDir(p) ![]u8`.
  - `tests/e2e/ui.zig`: `pub fn quiet() !void`, `pub fn settle() !void`, `pub fn idle(t: *Term) !void`, `pub fn quit(t: *Term) !void`.
  - `tests/e2e/permissions.zig`: `inline fn call(comptime name: []const u8, comptime args: []const u8) []const u8`, `fn contains(hay, needle) bool`.
  - Background job logs are `<session dir>/blobs/job-<id>.log`, ids from 1 (`ShellJobs.startInSession`, `next_id: u32 = 1`).
- Produces:
  - `Term.startControlling(p: *H.Project, args: []const []const u8) !*Term` — cx on an 80×24 pty that is its controlling terminal (cx leads the pty's session, in the foreground).

- [ ] **Step 1: Write the failing e2e test and the docs test**

In `tests/e2e/term.zig`, add after `const width = @import("width");`:

```zig
const pty_mod = @import("pty");
```

Inside `Term`, after `startSized`, add:

```zig
    /// `start`, with the pty as cx's controlling terminal, as in a terminal window: cx leads
    /// the pty's session (C1 R7: what its commands can open). `start` leaves cx in the test's
    /// own session.
    pub fn startControlling(p: *H.Project, args: []const []const u8) !*Term {
        if (p.env.get("TERM") == null) try p.env.put("TERM", "xterm-256color");
        const a = p.arena.allocator();
        // All that the child uses is made before the fork: the test process has threads.
        const argv = try a.allocSentinel(?[*:0]const u8, args.len + 1, null);
        argv[0] = (try a.dupeZ(u8, p.bin)).ptr;
        for (args, argv[1..]) |arg, *out| out.* = (try a.dupeZ(u8, arg)).ptr;
        const envp = try p.env.createPosixBlock(a, .{});
        const repo = try a.dupeZ(u8, p.repo);
        const t = try gpa.create(Term);
        errdefer gpa.destroy(t);
        const pt = try Pty.open(80, 24);
        errdefer pt.close();
        t.* = .{ .pty = pt, .vt = try .init(gpa, 80, 24, unitAt), .child = undefined };
        errdefer t.vt.deinit();
        const pid = try pty_mod.fork(execControlled, .{ pt, repo.ptr, argv, envp });
        t.child = .{ .id = pid, .thread_handle = {}, .stdin = null, .stdout = null, .stderr = null, .request_resource_usage_statistics = false };
        return t;
    }
```

After the end of `Term` (before the tests at the end of the file), add:

```zig
/// The child of `Term.startControlling`: takes the pty as its terminal, puts it on 0, 1 and 2,
/// and becomes cx. System calls only.
fn execControlled(pt: Pty, repo: [*:0]const u8, argv: [:null]?[*:0]const u8, envp: std.process.Environ.PosixBlock) !void {
    _ = std.posix.system.close(try pty_mod.takeTerminal(pt));
    for (0..3) |fd| if (std.posix.errno(std.posix.system.dup2(pt.slave, @intCast(fd))) != .SUCCESS) return error.Dup2Failed;
    if (std.posix.errno(std.posix.system.chdir(repo)) != .SUCCESS) return error.ChdirFailed;
    _ = std.posix.system.execve(argv[0].?, argv.ptr, envp.slice.ptr);
    return error.ExecFailed;
}
```

Append to `tests/e2e/permissions.zig`:

```zig
/// C1 R7: prints `opened` when `/dev/tty` opens, else `no-tty`. The quotes keep both words out
/// of the command's own text on the card. A failed redirection ends only the subshell, so it
/// prints one word in dash too (`exec 3</dev/tty` would end dash).
const tty_probe = "( : </dev/tty ) 2>/dev/null && echo op''ened || echo no''-tty";

/// A user hook that runs the probe into `hook-tty.txt` before each message.
const hook_probe =
    \\{"model":"fake/m","hooks":{"UserPromptSubmit":[{"hooks":[{"type":"command","command":"( : </dev/tty ) 2>/dev/null && echo opened > hook-tty.txt || echo no-tty > hook-tty.txt"}]}]}}
;

/// Until the log of background job 1 holds `want`.
fn waitJobLog(p: *H.Project, want: []const u8) !void {
    const path = try std.fs.path.join(p.arena.allocator(), &.{ try p.sessionDir(), "blobs", "job-1.log" });
    const end = term.nowMs() + term.wait_ms;
    var text: []const u8 = "";
    while (term.nowMs() < end) {
        if (std.Io.Dir.cwd().readFileAlloc(p.io, path, p.arena.allocator(), .limited(1 << 16))) |got| {
            text = got;
            if (contains(text, want)) return;
        } else |_| {}
        try p.io.sleep(.fromMilliseconds(50), .awake);
    }
    std.debug.print("job log lacks {s}: {s}\n", .{ want, text });
    return error.Timeout;
}

test "C1 R7: the shell tool and background jobs have no terminal; a hook still has cx's" {
    const p = try H.Project.init(call("shell", "{\"command\":\"" ++ tty_probe ++ "\"}") ++ done ++
        call("shell", "{\"command\":\"" ++ tty_probe ++ "\",\"background\":true}") ++ "{\"text\":\"Started.\"}\n");
    defer p.deinit();
    try p.env.put("CX_CONFIG_CONTENT", hook_probe);
    const t = try term.Term.startControlling(p, &.{});
    defer t.deinit();
    try t.see("fake/m · build · ask");
    try t.send("go\r");
    try t.see("Allow shell?");
    try ui.quiet();
    try t.send("y");
    try t.see("Finished.");
    try t.see("no-tty");
    try t.count("opened", 0);
    // The hook ran before the turn, in cx's session: the terminal opens for it.
    try std.testing.expectEqualStrings("opened\n", try p.readFile("hook-tty.txt"));
    try ui.idle(t);
    try ui.settle();
    try t.send("again\r");
    try t.see("Allow shell?");
    try ui.quiet();
    try t.send("y");
    try t.see("Started.");
    try waitJobLog(p, "no-tty");
    try ui.quit(t);
}

test "C1 R7: the docs say the model's commands have no terminal, and what to do instead" {
    const text = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, "docs/permissions.md", std.testing.allocator, .limited(1 << 20));
    defer std.testing.allocator.free(text);
    for ([_][]const u8{ "## Commands have no terminal", "`shell` tool", "background jobs", "/dev/tty", "`sudo`", "`ssh-agent`", "`sudo -A`", "credential helper", "Hooks and workflow checks" }) |w| {
        errdefer std.debug.print("docs/permissions.md lacks {s}\n", .{w});
        try expect(contains(text, w));
    }
}
```

- [ ] **Step 2: Run them to see them fail**

Run: `zig build && CX_BIN=$PWD/zig-out/bin/cx zig build e2e -Dtest-filter="C1 R7" --summary failures`
Expected: FAIL. The first test times out with `not on screen: no-tty` and a screen showing `opened` on the shell card (the command still shares cx's terminal); the second fails with `docs/permissions.md lacks ## Commands have no terminal`.

- [ ] **Step 3: Start the model's commands in a session of their own**

In `src/tools/shell_tool.zig`, make the foreground run read:

```zig
    const r = try shared.process.run(ctx.gpa, ctx.io, .{
        .argv = argv,
        .cwd = ctx.root,
        .env = if (git_env) |*m| m else ctx.env,
        .timeout_ms = timeout,
        .cancel = ctx.cancel,
        .max_output_bytes = max_output_bytes,
        // C1 R7 (D4): the model's command cannot reach the terminal (`/dev/tty`).
        .new_session = true,
    });
```

In `src/tools/shell_jobs.zig`, `startLocked`, make the call end:

```zig
            .pgid = 0,
            // C1 R7 (D4): a background job cannot reach the terminal (`/dev/tty`).
        }, .{ .new_session = true });
```

(Hooks, workflow checks, git, Keychain, gcloud, MCP servers, language servers and `launchDetached` keep `new_session` false.)

- [ ] **Step 4: Write the docs section**

In `docs/permissions.md`, insert before `## Web pages`:

```markdown
## Commands have no terminal

The commands that the model runs, with the `shell` tool and as background jobs, start in a session of their own, with no terminal. They cannot read what you type or write to your screen: a program that opens `/dev/tty` gets an error at once ("Device not configured" on macOS, "No such device or address" on Linux) instead of waiting for input that would never come. So `sudo` without `-S` or `-A`, an `ssh` password or passphrase prompt, a `git` credential prompt and editors such as `vim` fail fast.

To do such a thing:

- run the command yourself, in another terminal;
- load your keys into `ssh-agent`;
- use `sudo -A` with an askpass program;
- set up a git credential helper.

Hooks and workflow checks are your own commands, not the model's: they keep cx's terminal as before.

```

- [ ] **Step 5: Run the tests to see them pass**

Run: `zig build && CX_BIN=$PWD/zig-out/bin/cx zig build e2e -Dtest-filter="C1 R7" --summary failures`
Expected: PASS (2 tests).
Run: `CX_BIN=$PWD/zig-out/bin/cx zig build e2e -Dtest-filter="R4, R11, R16: a tool that never ends" --summary failures`
Expected: PASS (background jobs still end with cx).
Run: `zig build test -Dtest-filter="shell" --summary failures`
Expected: PASS.

- [ ] **Step 6: Check the sizes**

Run: `wc -l tests/e2e/term.zig tests/e2e/permissions.zig src/tools/shell_tool.zig src/tools/shell_jobs.zig`
Expected: about 250, 340, and the two tool files 2 lines longer than before; none over 1,500.

- [ ] **Step 7: Run `task ci` and commit**

Run: `task ci`
Expected: exit 0.

```bash
git add src/tools/shell_tool.zig src/tools/shell_jobs.zig tests/e2e/term.zig tests/e2e/permissions.zig docs/permissions.md
git commit -m "feat(tools): the shell tool and background jobs start in a session of their own, with no terminal; docs: commands have no terminal (C1 R7)

Claude-Session: https://claude.ai/code/session_013kg9L3isTJdk8x68gw6yuv"
```

---

### Task 5: `-c` continues the session used last; a blocked first message removes its session

**Implements:** R8 (D1, B31), R9 (B13)

**Files:**
- Modify: `src/session/store.zig`: `Store.newest` is rebuilt on `Store.list` (limit 1); new `Store.discard`; the doc comment of `max_index_bytes`
- Modify: `src/runtime/conversation.zig`: test "an unreadable index is not reported as a failed creation" (it now makes a session first); new test
- Modify: `src/ui/run.zig`: new field `Ui.discard_conv`; `runTurn` (the `.blocked` return); `drain` (the `if (ended)` block); new `fn discardSession`
- Modify: `src/cli/ask_cmd.zig`: `execute`, after `conv.close(); conv_open = false;`
- Modify: `docs/ui.md` (line 3)
- Test: `src/session/store.zig`, `src/runtime/conversation.zig`, `src/cli/ask_test.zig` (new `Harness.sessionExists`, test "R17: a blocked message is not logged and the session keeps no title" changed, new test), `src/ui/extension_test.zig` (test "R17: a message that a hook blocks ends the turn; …" changed, new test), `src/cli/help.zig` (docs test), `tests/e2e/e2e.zig` (R8), `tests/e2e/extensions.zig` (R9)

**Interfaces:**
- Consumes:
  - `pub fn list(self: *Store, arena: std.mem.Allocator, project_root: []const u8, max: usize) ![]const Summary` (`src/session/store.zig`; last used first, equal `updated_ms` keep the greater id first, children skipped, at most `max_listed_metas` metas read, a missing project folder gives `&.{}`);
  - `pub const Summary = struct { id: []const u8, title: []const u8, updated_ms: i64 }`;
  - `fn sessionDir(self: *Store, gpa: std.mem.Allocator, project_root: []const u8, id: []const u8) ![]u8`, `fn validId(id: []const u8) bool`;
  - `Session.id_buf: [20]u8`, `Session.close(self: *Session) void`, `Session.writeMeta(self: *Session, meta: Meta) !void`;
  - `std.Io.Dir.deleteTree(dir: Dir, io: Io, sub_path: []const u8) DeleteTreeError!void` (a missing path is no error; `DeleteTreeError` includes `error.Canceled`);
  - `Conversation.start(store: *session.Store, root: []const u8, choice: Choice, diag: *Diag) Error!*Conversation`, `Conversation.updateMeta(self, model, agent, mode: ?[]const u8, prompt) !void`;
  - `Ui.fresh_source: hooks_mod.Source`, `App.noteFmt(app, comptime fmt, args, style) !void`, `App.ledger: ?*runtime.Ledger`;
  - e2e: `H.Project.run(p, args, stdin) !Result` (`Result.stderr`), `ui.open`, `ui.idle`, `ui.quit`, `ui.settle`, `Term.send`, `Term.see`.
- Produces:
  - `pub fn newest(self: *Store, gpa: std.mem.Allocator, project_root: []const u8) !?[]u8` (signature unchanged; now the session used last);
  - `pub fn discard(self: *Store, project_root: []const u8, id: []const u8) !void` (deletes `sessions/<hash>/<id>/`; the `index.jsonl` line stays; `error.SessionNotFound` for an id that is not 20 lowercase hex characters).

- [ ] **Step 1: Write the failing tests for R8**

Append to `src/session/store.zig` (after the test "M3c R8: the meta keeps a mode, …"):

```zig
test "C1 R8: newest is the session used last; equal times go to the greater id; a child is passed by" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(home);
    var store = Store.init(gpa, io, home);
    // Ids sort by their millisecond: one apart, A's id is the smaller.
    const a = try store.create("/p", "m");
    const a_id = a.id_buf;
    try io.sleep(.fromMilliseconds(2), .awake);
    const b = try store.create("/p", "m");
    const b_id = b.id_buf;
    try b.writeMeta(.{ .id = b.id, .project_root = "/p", .created_ms = 1, .updated_ms = 100 });
    try a.writeMeta(.{ .id = a.id, .project_root = "/p", .created_ms = 1, .updated_ms = 200 });
    a.close();
    b.close();
    {
        const n = (try store.newest(gpa, "/p")).?;
        defer gpa.free(n);
        try std.testing.expectEqualStrings(&a_id, n);
    }
    // A child used later is never continued.
    try io.sleep(.fromMilliseconds(2), .awake);
    const c = try store.createChild("/p", "m", &a_id, "explore", "Find x");
    try c.writeMeta(.{ .id = c.id, .project_root = "/p", .created_ms = 1, .updated_ms = 300, .parent = &a_id, .agent = "explore" });
    c.close();
    {
        const n = (try store.newest(gpa, "/p")).?;
        defer gpa.free(n);
        try std.testing.expectEqualStrings(&a_id, n);
    }
    // Equal times: the greater id, B.
    const b2 = try store.open("/p", &b_id);
    try b2.writeMeta(.{ .id = b2.id, .project_root = "/p", .created_ms = 1, .updated_ms = 200 });
    b2.close();
    {
        const n = (try store.newest(gpa, "/p")).?;
        defer gpa.free(n);
        try std.testing.expectEqualStrings(&b_id, n);
    }
    try std.testing.expectEqual(@as(?[]u8, null), try store.newest(gpa, "/other"));
}
```

Append to `src/runtime/conversation.zig` (after the test "M3c R8: updateMeta and recordChoice write the mode; …"):

```zig
test "C1 R8: .newest opens the session used last, not the one made last" {
    const io = std.testing.io;
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var d: Diag = .{};
    const a = try Conversation.start(&t.store, "/p", .{ .new = "m" }, &d);
    const a_id = a.sess.id_buf;
    a.close();
    try io.sleep(.fromMilliseconds(2), .awake);
    const b = try Conversation.start(&t.store, "/p", .{ .new = "m" }, &d);
    b.close();
    try io.sleep(.fromMilliseconds(2), .awake);
    // A is used again: its meta's time is now the latest.
    const again = try Conversation.start(&t.store, "/p", .{ .id = &a_id }, &d);
    try again.updateMeta("m", "build", null, "later");
    again.close();
    const c = try Conversation.start(&t.store, "/p", .newest, &d);
    defer c.close();
    try std.testing.expectEqualStrings(&a_id, c.sess.id);
}
```

In the same file, the test "an unreadable index is not reported as a failed creation" reads the index only when the project has a session folder from now on. Replace its body with:

```zig
test "an unreadable index is not reported as a failed creation" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var d: Diag = .{};
    // C1 R8: `newest` reads the index (for the children) only when the project has sessions.
    (try Conversation.start(&t.store, "/p", .{ .new = "m" }, &d)).close();
    try t.tmp.dir.deleteFile(std.testing.io, "sessions/index.jsonl");
    try t.tmp.dir.createDirPath(std.testing.io, "sessions/index.jsonl");
    try std.testing.expectError(error.Reported, Conversation.start(&t.store, "/p", .newest, &d));
    try std.testing.expectEqualStrings("could not read the list of sessions: IsDir", d.text);
}
```

Append to `src/cli/help.zig`:

```zig
test "C1 R8: docs/ui.md says -c continues the session used last" {
    const gpa = std.testing.allocator;
    const doc = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, "docs/ui.md", gpa, .limited(1 << 20));
    defer gpa.free(doc);
    try std.testing.expect(std.mem.indexOf(u8, doc, "`cx -c` continues the project's session that you used last") != null);
    try std.testing.expect(std.mem.indexOf(u8, doc, "even if you have used an older one since") == null);
}
```

- [ ] **Step 2: Run the R8 tests to verify they fail**

Run: `zig build test -Dtest-filter="C1 R8" --summary failures`
Expected: FAIL. "C1 R8: newest is the session used last; …" fails at its first `expectEqualStrings` (`newest` gives B, the greater id); "C1 R8: .newest opens the session used last, …" fails the same way; the docs test fails (`docs/ui.md` still says "started last").

- [ ] **Step 3: Rebuild `newest` on `list`, and the docs**

In `src/session/store.zig`, replace the whole `newest` function (doc comment included) with:

```zig
    /// C1 R8 (D1): the project's top-level session that was used last, as `/resume` lists them:
    /// the greatest `updated_ms` in `meta.json`, the greater id on equal times; never a child.
    /// Reads what `list` reads. Null when there is none. Caller owns it.
    pub fn newest(self: *Store, gpa: std.mem.Allocator, project_root: []const u8) !?[]u8 {
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        const got = try self.list(arena.allocator(), project_root, 1);
        if (got.len == 0) return null;
        return try gpa.dupe(u8, got[0].id);
    }
```

Change the doc comment of `max_index_bytes` from `/// Cap on \`index.jsonl\` bytes read by \`newest\`.` to:

```zig
/// Cap on `index.jsonl` bytes read by `children` and `childIds`.
```

In `docs/ui.md` line 3, replace the sentence `` `cx -c` continues the session of the project that was started last, even if you have used an older one since. `` with:

```markdown
`cx -c` continues the project's session that you used last: the one `/resume` lists first.
```

- [ ] **Step 4: Run the R8 tests to verify they pass**

Run: `zig build test -Dtest-filter="C1 R8" --summary failures`
Expected: PASS.
Run: `zig build test -Dtest-filter="newest" --summary failures`
Expected: PASS (the older tests "M3b R17: a child's id is refused and names its parent; newest opens the parent" and "meta, index, and newest per project; files are private" still hold).
Run: `zig build test -Dtest-filter="unreadable index" --summary failures`
Expected: PASS.

- [ ] **Step 5: Write the failing tests for R9**

Append to `src/session/store.zig`:

```zig
test "C1 R9: discard deletes a closed session's folder; -r then finds it no more and newest passes it by" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(home);
    var store = Store.init(gpa, io, home);
    const a = try store.create("/p", "m");
    const a_id = a.id_buf;
    a.close();
    try io.sleep(.fromMilliseconds(2), .awake);
    const b = try store.create("/p", "m");
    const b_id = b.id_buf;
    const b_dir = try gpa.dupe(u8, b.dir_path);
    defer gpa.free(b_dir);
    b.close();
    try store.discard("/p", &b_id);
    try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(io, b_dir, .{}));
    try std.testing.expectError(error.SessionNotFound, store.open("/p", &b_id));
    // Its index line stays; `newest` reads the folders.
    const index = try tmp.dir.readFileAlloc(io, "sessions/index.jsonl", gpa, .limited(1 << 20));
    defer gpa.free(index);
    try std.testing.expect(std.mem.indexOf(u8, index, &b_id) != null);
    const n = (try store.newest(gpa, "/p")).?;
    defer gpa.free(n);
    try std.testing.expectEqualStrings(&a_id, n);
    // Again: nothing is left to delete, and that is no error. A bad id names no folder.
    try store.discard("/p", &b_id);
    try std.testing.expectError(error.SessionNotFound, store.discard("/p", "../../x"));
}
```

In `src/cli/ask_test.zig`, add to `Harness` (after `fn exists`):

```zig
    /// C1 R9: the folder of session `id` of the project is there.
    fn sessionExists(h: *Harness, id: []const u8) bool {
        const hash = shared.paths.projectHash(h.repo);
        var buf: [128]u8 = undefined;
        const rel = std.fmt.bufPrint(&buf, "home/sessions/{s}/{s}", .{ &hash, id }) catch return false;
        return h.exists(rel);
    }
```

In the test "R17: a blocked message is not logged and the session keeps no title", replace the three lines

```zig
    const id = try h.arena.allocator().dupe(u8, o.out[at..][0..20]);
    try std.testing.expect(!contains(try h.sessionLog(id), "secret plan"));
    try std.testing.expectEqualStrings("", (try h.meta(id)).title);
```

with

```zig
    const id = try h.arena.allocator().dupe(u8, o.out[at..][0..20]);
    // C1 R9: the session that the blocked message made is gone, with all of it.
    try std.testing.expect(!h.sessionExists(id));
```

and, in the same test, right after `try std.testing.expectEqual(@as(u8, 2), r.code);`, add:

```zig
    // C1 R9: a block in an existing session keeps it.
    try std.testing.expect(h.sessionExists(id2));
```

Append to `src/cli/ask_test.zig`:

```zig
test "C1 R9: cx ask: a blocked first message leaves no session; -c finds none, -r refuses its id" {
    const h = try Harness.init(text_script);
    defer h.deinit();
    try h.env.put("CX_CONFIG_CONTENT",
        \\{"hooks":{"UserPromptSubmit":[{"hooks":[{"type":"command","command":"exit 2"}]}]}}
    );
    const o = try h.ask_(&.{ "--json", "--model", "fake/m", "secret plan" }, null);
    try std.testing.expectEqual(@as(u8, 2), o.code);
    const tag = "\"session\":\"";
    const at = std.mem.indexOf(u8, o.out, tag).? + tag.len;
    const id = try h.arena.allocator().dupe(u8, o.out[at..][0..20]);
    try std.testing.expect(!h.sessionExists(id));
    _ = h.env.swapRemove("CX_CONFIG_CONTENT");
    const c = try h.ask_(&.{ "-c", "--model", "fake/m", "hi" }, null);
    try std.testing.expectEqual(@as(u8, 1), c.code);
    try std.testing.expectEqualStrings("cx: " ++ runtime.conversation.no_session_text ++ "\n", c.err);
    const r = try h.ask_(&.{ "-r", id, "--model", "fake/m", "hi" }, null);
    try std.testing.expectEqual(@as(u8, 1), r.code);
    try std.testing.expect(contains(r.err, "not found in this project"));
}
```

In `src/ui/extension_test.zig`, in the test "R17: a message that a hook blocks ends the turn; its reason is shown, nothing is logged, Up brings it back", replace

```zig
    const log = try ui.conv.?.sess.logBytes(gpa);
    defer gpa.free(log);
    try expect(!contains(log, "secret plan"));
    // No title from a message that was not logged.
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const rt = ui.rt.?;
    const all = try rt.store.list(arena.allocator(), rt.root, 10);
    try expect(all.len == 1 and all[0].title.len == 0);
```

with

```zig
    // C1 R9: the session that the message made is gone, so nothing of it is logged.
    try expect(ui.conv == null and ui.app.ledger == null);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const rt = ui.rt.?;
    try expect((try rt.store.list(arena.allocator(), rt.root, 10)).len == 0);
```

Append to `src/ui/extension_test.zig`:

```zig
test "C1 R9: a blocked first message removes its new session; the next one starts with the same source; an existing session stays" {
    // Blocks while `once` (in the project, the hook's folder) is missing, and makes it.
    const t = try TestUi.initWith("{\"text\":\"Done.\"}\n",
        \\{"model":"fake/m","hooks":{"UserPromptSubmit":[{"hooks":[{"type":"command","command":"test -e once || { touch once; exit 2; }"}]}]}}
    , null);
    defer t.deinit();
    const ui = &t.ui;
    const rt = ui.rt.?;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    try t.typed("/clear\r", 1);
    try ui.act();
    try t.typed("blocked\r", 2);
    try runTurn(t);
    try expect(ui.conv == null and ui.app.ledger == null);
    try std.testing.expectEqual(hooks.Source.clear, ui.fresh_source);
    try expect((try rt.store.list(arena.allocator(), rt.root, 10)).len == 0);
    try t.typed("passes\r", 3);
    try runTurn(t);
    const id = ui.conv.?.sess.id_buf;
    try std.testing.expectEqual(hooks.Source.clear, ui.conv.?.hook_session.source);
    const n = (try rt.store.newest(gpa, rt.root)).?;
    defer gpa.free(n);
    try std.testing.expectEqualStrings(&id, n);
    // A block in a session that is there already leaves it.
    try t.tmp.dir.deleteFile(std.testing.io, "repo/once");
    try t.typed("blocked again\r", 4);
    try runTurn(t);
    try std.testing.expectEqualStrings(&id, ui.conv.?.sess.id);
    try expect((try rt.store.list(arena.allocator(), rt.root, 10)).len == 1);
}
```

- [ ] **Step 6: Run the R9 tests to verify they fail**

Run: `zig build test -Dtest-filter="C1 R9" --summary failures`
Expected: FAIL to compile: `error: no field or member function named 'discard' in 'session.store.Store'` (and the same for the changed `R17` tests once it compiles: `ui.conv == null` is false, `sessionExists(id)` is true).

- [ ] **Step 7: Write `Store.discard` and use it in the UI and in `cx ask`**

In `src/session/store.zig`, add to `Store` right after `open`:

```zig
    /// C1 R9: deletes the folder of the closed session `id`: log, meta, lock and blobs. Its line
    /// in `index.jsonl` stays; `newest` (R8) and `list` read folders, and `open` refuses the id
    /// as `error.SessionNotFound`. A folder that is gone already is no error.
    pub fn discard(self: *Store, project_root: []const u8, id: []const u8) !void {
        if (!validId(id)) return error.SessionNotFound;
        const dir_path = try self.sessionDir(self.gpa, project_root, id);
        defer self.gpa.free(dir_path);
        try std.Io.Dir.cwd().deleteTree(self.io, dir_path);
    }
```

In `src/ui/run.zig`, add to `Ui` right after `turn_skill: bool = false,`:

```zig
    /// C1 R9: the turn that ran made its session, and a hook blocked its first message. Set by
    /// the turn's task; read by the loop after it awaited the task.
    discard_conv: bool = false,
```

In `runTurn`, replace

```zig
        if (r) |res| {
            // R17: nothing was logged, so the session's title and time stay.
            if (res.status == .blocked) return .{ .status = .blocked };
        } else |_| ui.turn_broke = true;
```

with

```zig
        if (r) |res| {
            // R17: nothing was logged, so the session's title and time stay. C1 R9: a session
            // this turn made holds nothing; the loop removes it once the turn has ended.
            if (res.status == .blocked) {
                ui.discard_conv = created;
                return .{ .status = .blocked };
            }
        } else |_| ui.turn_broke = true;
```

In `drain`, replace

```zig
        if (ended) |o| {
            try ui.app.turnEnded(o, ui.now());
            if (ui.turn_broke) try ui.reloadSession();
        }
```

with

```zig
        if (ended) |o| {
            try ui.app.turnEnded(o, ui.now());
            if (ui.turn_broke) try ui.reloadSession();
            if (ui.discard_conv) try ui.discardSession();
        }
```

Add to `Ui` right after `reloadSession`:

```zig
    /// C1 R9: removes the session that a blocked first message made, folder and all. No job,
    /// tool or approval belongs to it yet. `fresh_source` stays, so the next message makes a
    /// session with the same SessionStart source. A failed delete leaves the empty session and
    /// says so; it is never an error of the turn.
    fn discardSession(ui: *Ui) !void {
        ui.discard_conv = false;
        const conv = ui.conv orelse return;
        const rt = ui.rt.?;
        const id = conv.sess.id_buf;
        ui.app.ledger = null; // it points into the conversation
        @atomicStore(?*runtime.Conversation, &ui.conv, null, .release);
        conv.close();
        rt.store.discard(rt.root, &id) catch |e| {
            if (e == error.Canceled) return e;
            try ui.app.noteFmt("the empty session could not be removed: {t}", .{e}, .{ .fg = .gray });
        };
    }
```

In `src/cli/ask_cmd.zig` `execute`, right after

```zig
    conv.close();
    conv_open = false;
```

add

```zig
    // C1 R9: a session this run made, whose first message was blocked, holds nothing: it goes.
    if (blocked and !resumed) rt.store.discard(rt.root, id_buf[0..id_len]) catch |e| {
        if (e == error.Canceled) return e;
        err.print("cx: warning: could not remove the empty session: {t}\n", .{e}) catch {};
    };
```

(The `turn_end` line that follows still names the id, as before.)

- [ ] **Step 7b: Check the sizes**

Run: `wc -l src/ui/run.zig src/session/store.zig src/cli/ask_cmd.zig`
Expected: about 1,125, 1,040 and 598; none over 1,500.

- [ ] **Step 8: Run the R9 tests to verify they pass**

Run: `zig build test -Dtest-filter="C1 R9" --summary failures`
Expected: PASS.
Run: `zig build test -Dtest-filter="R17" --summary failures`
Expected: PASS (the two changed M2c R17 tests, in `ask_test.zig` and `extension_test.zig`).

- [ ] **Step 9: Write the end-to-end tests**

Append to `tests/e2e/e2e.zig`:

```zig
/// The id in plain mode's last `session: <id>` line.
fn sessionOf(stderr: []const u8) []const u8 {
    const tag = "session: ";
    const at = std.mem.lastIndexOf(u8, stderr, tag).? + tag.len;
    return stderr[at..][0..20];
}

test "C1 R8: cx ask -c continues the session used last, not the one started last" {
    const p = try H.Project.init("{\"text\":\"one\",\"finish\":\"stop\"}\n" ++ "{\"text\":\"two\",\"finish\":\"stop\"}\n" ++ "{\"text\":\"three\",\"finish\":\"stop\"}\n" ++ "{\"text\":\"four\",\"finish\":\"stop\"}\n");
    defer p.deinit();
    const first = try p.run(&.{ "ask", "first" }, null);
    try std.testing.expectEqual(@as(u8, 0), first.code);
    const a = try p.arena.allocator().dupe(u8, sessionOf(first.stderr));
    const second = try p.run(&.{ "ask", "second" }, null);
    try std.testing.expectEqual(@as(u8, 0), second.code);
    try std.testing.expect(!std.mem.eql(u8, a, sessionOf(second.stderr)));
    // The older session is used again: now it is the one used last.
    const third = try p.run(&.{ "ask", "-r", a, "third" }, null);
    try std.testing.expectEqual(@as(u8, 0), third.code);
    const r = try p.run(&.{ "ask", "-c", "fourth" }, null);
    try std.testing.expectEqual(@as(u8, 0), r.code);
    try std.testing.expectEqualStrings(a, sessionOf(r.stderr));
}
```

Append to `tests/e2e/extensions.zig`:

```zig
/// C1 R9: the session folders of every project under `home/sessions`.
fn sessionFolders(p: *H.Project) !usize {
    var sessions = p.tmp.dir.openDir(p.io, "home/sessions", .{ .iterate = true }) catch |e| switch (e) {
        error.FileNotFound => return 0,
        else => return e,
    };
    defer sessions.close(p.io);
    var n: usize = 0;
    var it = sessions.iterate();
    while (try it.next(p.io)) |e| {
        if (e.kind != .directory) continue;
        var proj = try sessions.openDir(p.io, e.name, .{ .iterate = true });
        defer proj.close(p.io);
        var it2 = proj.iterate();
        while (try it2.next(p.io)) |e2| n += @intFromBool(e2.kind == .directory);
    }
    return n;
}

test "C1 R9: a blocked first message leaves no session folder; the next message makes one that cx -c finds" {
    const p = try H.Project.init("{\"text\":\"Made it.\"}\n{\"text\":\"Again.\"}\n");
    defer p.deinit();
    // Blocks while `once` is missing in the project, and makes it.
    try p.env.put("CX_CONFIG_CONTENT",
        \\{"model":"fake/m","hooks":{"UserPromptSubmit":[{"hooks":[{"type":"command","command":"test -e once || { touch once; echo 'not yet' >&2; exit 2; }"}]}]}}
    );
    const t = try ui.open(p, &.{});
    defer t.deinit();
    try t.send("hello\r");
    try t.see("blocked by hook: not yet");
    try ui.idle(t);
    try std.testing.expectEqual(@as(usize, 0), try sessionFolders(p));
    try ui.settle();
    try t.send("second\r");
    try t.see("Made it.");
    try ui.idle(t);
    try std.testing.expectEqual(@as(usize, 1), try sessionFolders(p));
    try ui.quit(t);
    const r = try p.run(&.{ "ask", "-c", "more" }, null);
    try std.testing.expectEqual(@as(u8, 0), r.code);
    try expect(contains(r.stdout, "Again."));
    try std.testing.expectEqual(@as(usize, 1), try sessionFolders(p));
}
```

- [ ] **Step 10: Run the end-to-end tests**

Run: `zig build && CX_BIN=$PWD/zig-out/bin/cx zig build e2e -Dtest-filter="C1 R8" --summary failures`
Expected: PASS.
Run: `CX_BIN=$PWD/zig-out/bin/cx zig build e2e -Dtest-filter="C1 R9" --summary failures`
Expected: PASS.
Run: `CX_BIN=$PWD/zig-out/bin/cx zig build e2e -Dtest-filter="R27, R28, R29: /resume" --summary failures`
Expected: PASS (its `-c` still takes the second session, which was both used and made last).

- [ ] **Step 11: Run `task ci` and commit**

Run: `task ci`
Expected: exit 0.

```bash
git add src/session/store.zig src/runtime/conversation.zig src/ui/run.zig src/cli/ask_cmd.zig src/cli/ask_test.zig src/ui/extension_test.zig src/cli/help.zig docs/ui.md tests/e2e/e2e.zig tests/e2e/extensions.zig
git commit -m "fix(session): -c continues the session used last; a blocked first message removes the session it made (C1 R8, R9)

Claude-Session: https://claude.ai/code/session_013kg9L3isTJdk8x68gw6yuv"
```

---

### Task 6: `--agent`'s model wins on resume; `.cx/agents` at `$HOME` is read once

**Implements:** R10 (D2, B32), R26 (B17)

**Files:**
- Modify: `src/subagent/discover.zig`: new `pub fn startModel`; `find` skips `<root>/.cx/agents` when it is `<home>/agents`; new `fn sameFolder`
- Modify: `src/subagent/subagent.zig`: `pub const startModel = discover.startModel;`
- Modify: `src/ui/load.zig`: `Load.run` (the last two lines, `l.model = …`)
- Modify: `src/cli/ask_cmd.zig`: `execute` (the model precedence block before `openConversation`, and `const model = …` after `subagent.choose`)
- Modify: `src/ui/test_ui.zig`: `TestUi.Extra` gains `cont` and `session_model`; `initExtra` uses them
- Modify: `docs/agents.md` (the last bullet of "Choosing the agent", line 24)
- Test: `src/subagent/discover.zig`, `src/ui/agent_test.zig`, `src/cli/ask_test.zig`, `src/cli/help.zig` (docs test)

**Interfaces:**
- Consumes:
  - `pub fn choose(set: *const Set, given: ?[]const u8, recorded: []const u8, default_agent: ?[]const u8) Chosen` (`src/subagent/discover.zig`);
  - `pub fn primary(self: *const Set, name: []const u8) ?*const Agent`; `Agent.model: ?[]const u8`;
  - `fn realPath(a: std.mem.Allocator, io: std.Io, path: []const u8) error{ OutOfMemory, Canceled }!?[]const u8` (null when it cannot be resolved);
  - `Found.folder(f: *Found, path: []const u8, shown: []const u8, inside: ?[]const u8) error{ OutOfMemory, Canceled }!void`;
  - `Conversation.recorded_model: []const u8`, `Conversation.recorded_agent: []const u8`;
  - `run.Options.cont: bool`, `run.Options.agent: ?[]const u8`, `run.Options.model: ?[]const u8`; `App.model: ?[]const u8`;
  - `session.Store.init(gpa, io, home) Store`, `Store.create(self, project_root, model) !*Session`.
- Produces:
  - `pub fn startModel(set: *const Set, model_flag: ?[]const u8, given: ?[]const u8, recorded_agent: []const u8, recorded_model: []const u8, default_agent: ?[]const u8, fallback: ?[]const u8) ?[]const u8` (`subagent.startModel`);
  - `TestUi.Extra.cont: bool = false`, `TestUi.Extra.session_model: ?[]const u8 = null` (a session with that model is made in the project before loading).

- [ ] **Step 1: Write the failing tests for R26**

Append to `src/subagent/discover.zig`:

```zig
test "C1 R26: with the project at $HOME, .cx/agents is ~/.cx/agents and is read once, as the user's" {
    var f = try Fixture.init();
    defer f.deinit();
    var buf: [64]u8 = undefined;
    // 150 files: read twice they would count 300 toward the cap of 200.
    for (0..150) |i| try f.write(try std.fmt.bufPrint(&buf, ".cx/agents/a{d:0>3}.md", .{i}), "---\ndescription: A\nmode: primary\n---\nPrompt.\n");
    const home = try std.fs.path.join(f.arena.allocator(), &.{ f.base, ".cx" });
    const cfg: config.Config = .{};
    var set = try find(std.testing.allocator, test_io, home, f.base, .{}, &cfg);
    defer set.deinit();
    try std.testing.expectEqual(@as(usize, defs.builtins.len + 150), set.agents.len);
    try std.testing.expectEqual(@as(usize, 0), set.skipped.len);
    try std.testing.expectEqual(@as(usize, 0), set.notes.len);
    const x = set.get("a000").?;
    try std.testing.expectEqualStrings("~/.cx/agents/a000.md", x.source);
    try std.testing.expectEqual(defs.PromptSource.user, x.prompt_source);
}
```

- [ ] **Step 2: Run it to verify it fails**

Run: `zig build test -Dtest-filter="C1 R26" --summary failures`
Expected: FAIL: `expected 0, found 50` on `set.skipped.len`. The 150 files are read as the user's, which leaves 50 of the 200-file cap: 50 project copies are read and skipped with "a project agent cannot replace one that exists", and the other 100 are left out with the note "more than 200 agent files; 100 left out".

- [ ] **Step 3: Read the folder once**

In `src/subagent/discover.zig` `find`, replace

```zig
    try f.folder(try std.fs.path.join(a, &.{ home, "agents" }), "~/.cx/agents", null);
    const real_root = try realPath(a, io, root) orelse root;
    try f.folder(try std.fs.path.join(a, &.{ root, ".cx", "agents" }), ".cx/agents", real_root);
```

with

```zig
    const user_folder = try std.fs.path.join(a, &.{ home, "agents" });
    try f.folder(user_folder, "~/.cx/agents", null);
    const real_root = try realPath(a, io, root) orelse root;
    const project_folder = try std.fs.path.join(a, &.{ root, ".cx", "agents" });
    // C1 R26: with the project at `$HOME`, `.cx/agents` is the user's folder, read just above.
    if (!try sameFolder(a, io, user_folder, project_folder)) try f.folder(project_folder, ".cx/agents", real_root);
```

Add after `fn realPath`:

```zig
/// C1 R26: both exist and have one real path.
fn sameFolder(a: std.mem.Allocator, io: std.Io, x: []const u8, y: []const u8) error{ OutOfMemory, Canceled }!bool {
    const rx = try realPath(a, io, x) orelse return false;
    const ry = try realPath(a, io, y) orelse return false;
    return std.mem.eql(u8, rx, ry);
}
```

- [ ] **Step 4: Run it to verify it passes**

Run: `zig build test -Dtest-filter="C1 R26" --summary failures`
Expected: PASS.
Run: `zig build test -Dtest-filter="M3b R" --summary failures`
Expected: PASS.

- [ ] **Step 5: Write the failing tests for R10**

Append to `src/subagent/discover.zig`:

```zig
test "C1 R10: the start model: --model, --agent's, the session's, the agent in effect, then the fallback" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.write("home/agents/rev.md", "---\ndescription: R\nmode: primary\nmodel: fake/a\n---\n");
    try f.write("home/agents/bare.md", "---\ndescription: B\nmode: primary\n---\n");
    const cfg: config.Config = .{};
    var set = try f.find_(.{}, &cfg);
    defer set.deinit();
    const C = struct { flag: ?[]const u8, given: ?[]const u8, rec_agent: []const u8, rec_model: []const u8, default: ?[]const u8, fallback: ?[]const u8, want: ?[]const u8 };
    for ([_]C{
        // --model wins over everything.
        .{ .flag = "fake/x", .given = "rev", .rec_agent = "", .rec_model = "fake/s", .default = null, .fallback = "fake/cfg", .want = "fake/x" },
        // --agent's model wins over the session's.
        .{ .flag = null, .given = "rev", .rec_agent = "", .rec_model = "fake/s", .default = null, .fallback = "fake/cfg", .want = "fake/a" },
        // --agent without a model: the session's.
        .{ .flag = null, .given = "bare", .rec_agent = "rev", .rec_model = "fake/s", .default = null, .fallback = "fake/cfg", .want = "fake/s" },
        // A refused --agent counts for nothing.
        .{ .flag = null, .given = "explore", .rec_agent = "", .rec_model = "fake/s", .default = null, .fallback = "fake/cfg", .want = "fake/s" },
        // Without --agent, the session keeps its model over its agent's.
        .{ .flag = null, .given = null, .rec_agent = "rev", .rec_model = "fake/s", .default = null, .fallback = "fake/cfg", .want = "fake/s" },
        // No recorded model: the session's agent's, or default_agent's.
        .{ .flag = null, .given = null, .rec_agent = "rev", .rec_model = "", .default = null, .fallback = "fake/cfg", .want = "fake/a" },
        .{ .flag = null, .given = "bare", .rec_agent = "", .rec_model = "", .default = "rev", .fallback = "fake/cfg", .want = "fake/a" },
        // Then config and CX_MODEL, then none.
        .{ .flag = null, .given = null, .rec_agent = "", .rec_model = "", .default = null, .fallback = "fake/cfg", .want = "fake/cfg" },
        .{ .flag = null, .given = null, .rec_agent = "", .rec_model = "", .default = null, .fallback = null, .want = null },
    }) |c| try expectOptStr(c.want, startModel(&set, c.flag, c.given, c.rec_agent, c.rec_model, c.default, c.fallback));
}
```

In `src/ui/test_ui.zig`, add at the top with the other imports:

```zig
const session = @import("../session/session.zig");
```

Add two fields to `TestUi.Extra` (after `log: bool = false,`):

```zig
        /// `-c` (C1 R10).
        cont: bool = false,
        /// A session with this recorded model is made in the project before loading (C1 R10).
        session_model: ?[]const u8 = null,
```

In `initExtra`, right before `t.pty = try Pty.open(80, 24);`, add:

```zig
        if (extra.session_model) |m| {
            var store = session.Store.init(gpa, io, try std.fs.path.join(a, &.{ base, "home" }));
            (try store.create(try std.fs.path.join(a, &.{ base, "repo" }), m)).close();
        }
```

and in its `try t.ui.init(.{ … })` call add `.cont = extra.cont,` after `.model = extra.model`, so that the call reads:

```zig
        try t.ui.init(.{ .gpa = gpa, .io = io, .env = &t.env, .in = t.pty.slave, .out = t.pty.slave, .cwd = try std.fs.path.join(a, &.{ base, "repo" }), .walk = null, .mode = extra.mode, .agent = extra.agent, .model = extra.model, .cont = extra.cont });
```

Append to `src/ui/agent_test.zig`:

```zig
/// C1 R10: `rev` with model `fake/m2` (the file's `rev_config` gives it `fake/other`).
const rev_m2_config = "{\"model\":\"fake/m\",\"agent\":{\"rev\":{\"description\":\"Reviews\",\"mode\":\"primary\",\"model\":\"fake/m2\"}}}";

test "C1 R10: cx -c --agent starts on the agent's model unless --model; without --agent, or a refused one, on the session's" {
    const Case = struct { agent: ?[]const u8, model: ?[]const u8, want: []const u8 };
    for ([_]Case{
        .{ .agent = "rev", .model = null, .want = "fake/m2" },
        .{ .agent = "rev", .model = "fake/m3", .want = "fake/m3" },
        .{ .agent = null, .model = null, .want = "fake/m1" },
        .{ .agent = "explore", .model = null, .want = "fake/m1" },
    }) |c| {
        const t = try TestUi.initExtra("", rev_m2_config, &.{}, .{ .agent = c.agent, .model = c.model, .cont = true, .session_model = "fake/m1" });
        defer t.deinit();
        try expect(t.ui.conv != null);
        try std.testing.expectEqualStrings(c.want, t.ui.app.model.?);
    }
}
```

Append to `src/cli/ask_test.zig`:

```zig
test "C1 R10: cx ask -c --agent takes the agent's model over the session's; --model still wins; without --agent the session's" {
    const h = try Harness.init(text_script ++ text_script ++ text_script ++ text_script);
    defer h.deinit();
    try h.env.put("CX_CONFIG_CONTENT", "{\"agent\":{\"rev\":{\"description\":\"Reviews\",\"mode\":\"primary\",\"model\":\"fake/m2\"}}}");
    const first = try h.ask_(&.{ "--model", "fake/m1", "one" }, null);
    try std.testing.expectEqual(@as(u8, 0), first.code);
    const id = try h.arena.allocator().dupe(u8, Harness.sessionId(first));
    const x = try h.ask_(&.{ "-c", "--agent", "rev", "two" }, null);
    try std.testing.expectEqual(@as(u8, 0), x.code);
    try std.testing.expectEqualStrings("fake/m2", (try h.meta(id)).model);
    const m = try h.ask_(&.{ "-c", "--agent", "rev", "--model", "fake/m3", "three" }, null);
    try std.testing.expectEqual(@as(u8, 0), m.code);
    try std.testing.expectEqualStrings("fake/m3", (try h.meta(id)).model);
    // The session's agent is rev now, but without --agent its recorded model stays.
    const k = try h.ask_(&.{ "-c", "four" }, null);
    try std.testing.expectEqual(@as(u8, 0), k.code);
    try std.testing.expectEqualStrings("rev", (try h.meta(id)).agent);
    try std.testing.expectEqualStrings("fake/m3", (try h.meta(id)).model);
}
```

Append to `src/cli/help.zig`:

```zig
test "C1 R10: docs/agents.md states the start order of the model" {
    const gpa = std.testing.allocator;
    const doc = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, "docs/agents.md", gpa, .limited(1 << 20));
    defer gpa.free(doc);
    try std.testing.expect(std.mem.indexOf(u8, doc, "The order for the first model is `--model`; the model of the agent that `--agent` chose; the session's model; the model of the session's agent or of `default_agent`; `model` in config; then `CX_MODEL`.") != null);
}
```

- [ ] **Step 6: Run them to verify they fail**

Run: `zig build test -Dtest-filter="C1 R10" --summary failures`
Expected: FAIL to compile: `error: use of undeclared identifier 'startModel'` in `discover.zig` (the first compile error; `agent_test.zig`'s new constant is `rev_m2_config`, so it does not clash with the existing `rev_config`). (After Step 7's first part only, the UI and `cx ask` tests fail with `expected "fake/m2", found "fake/m1"`.)

- [ ] **Step 7: Write `startModel` and use it in the UI and in `cx ask`**

In `src/subagent/discover.zig`, add right after `choose`:

```zig
/// C1 R10 (D2): the model a conversation starts on. `--model`; the model of the agent that
/// `--agent` named, unless it was refused; the session's recorded model (empty: none); the model
/// of the agent in effect without `--agent` (the session's, else `default_agent`); then
/// `fallback` (`model` in config, then `CX_MODEL`). Null: none.
pub fn startModel(set: *const Set, model_flag: ?[]const u8, given: ?[]const u8, recorded_agent: []const u8, recorded_model: []const u8, default_agent: ?[]const u8, fallback: ?[]const u8) ?[]const u8 {
    if (model_flag) |m| return m;
    if (given) |g| if (set.primary(g)) |x| if (x.model) |m| return m;
    if (recorded_model.len > 0) return recorded_model;
    if (choose(set, null, recorded_agent, default_agent).agent.model) |m| return m;
    return fallback;
}
```

In `src/subagent/subagent.zig`, after `pub const choose = discover.choose;` add:

```zig
pub const startModel = discover.startModel;
```

In `src/ui/load.zig` `Load.run`, replace the last two lines

```zig
        // As in `cx ask`: the option, the session's model, the agent's, the config, the environment.
        const recorded = if (l.conv) |c| c.recorded_model else "";
        l.model = try a.dupe(u8, o.model orelse if (recorded.len > 0) recorded else chosen.agent.model orelse rt.cfg.model orelse o.env.get("CX_MODEL") orelse "");
```

with

```zig
        // C1 R10 (D2), as in `cx ask`: the option, `--agent`'s model, the session's, the model of
        // the agent in effect without `--agent`, the config, the environment.
        const recorded = if (l.conv) |c| c.recorded_model else "";
        const recorded_agent = if (l.conv) |c| c.recorded_agent else "";
        l.model = try a.dupe(u8, subagent.startModel(&rt.agents, o.model, o.agent, recorded_agent, recorded, rt.cfg.default_agent, rt.cfg.model orelse o.env.get("CX_MODEL")) orelse "");
```

In `src/cli/ask_cmd.zig` `execute`, replace

```zig
    // Model precedence: --model, then (when resuming) the session's recorded model, then the
    // agent's, then config, then CX_MODEL. A new session needs one before it is created.
    const fallback_model = rt.cfg.model orelse nonEmpty(ctx.env.get("CX_MODEL"));
    const first_agent = subagent.choose(&rt.agents, a.agent, "", rt.cfg.default_agent).agent;
    if (!resumed and a.model == null and first_agent.model == null and fallback_model == null) {
```

with

```zig
    // C1 R10 (D2): --model, the --agent's model, (when resuming) the session's recorded model,
    // the model of the agent in effect without --agent, then config, then CX_MODEL. A new
    // session needs one before it is created.
    const fallback_model = rt.cfg.model orelse nonEmpty(ctx.env.get("CX_MODEL"));
    const new_model = subagent.startModel(&rt.agents, a.model, a.agent, "", "", rt.cfg.default_agent, fallback_model);
    if (!resumed and new_model == null) {
```

replace

```zig
    const conv = openConversation(rt, a, a.model orelse first_agent.model orelse fallback_model orelse "", err) catch |e| switch (e) {
```

with

```zig
    const conv = openConversation(rt, a, new_model orelse "", err) catch |e| switch (e) {
```

and replace

```zig
    const model = a.model orelse (if (resumed) nonEmpty(conv.recorded_model) else null) orelse chosen.agent.model orelse fallback_model orelse {
```

with

```zig
    const model = subagent.startModel(&rt.agents, a.model, a.agent, conv.recorded_agent, if (resumed) conv.recorded_model else "", rt.cfg.default_agent, fallback_model) orelse {
```

(`chosen` stays: it is the turn's agent and gives the `fell_back` warning.)

In `docs/agents.md`, replace the bullet

```markdown
- An agent with a `model` brings it along when you choose it, unless you started cx with `--model`. The order for the first model is `--model`, the session's model, the agent's, `model` in config, then `CX_MODEL`.
```

with

```markdown
- An agent with a `model` brings it along when you choose it, unless you started cx with `--model`. The order for the first model is `--model`; the model of the agent that `--agent` chose; the session's model; the model of the session's agent or of `default_agent`; `model` in config; then `CX_MODEL`. So `cx -c --agent review` continues the session on `review`'s model, as `/agent review` would, and `cx -c` alone keeps the session's model.
```

- [ ] **Step 8: Run them to verify they pass**

Run: `zig build test -Dtest-filter="C1 R10" --summary failures`
Expected: PASS.
Run: `zig build test -Dtest-filter="ask -c / -r" --summary failures`
Expected: PASS (without `--agent` the recorded model still wins over config and `CX_MODEL`).
Run: `zig build test -Dtest-filter="M3b R" --summary failures`
Expected: PASS (including "M3b R1, R5: an agent's model stands in for a missing one; …" and "M3b R9: an --agent that cannot be the primary one exits 1 before a session exists").

- [ ] **Step 9: Run `task ci` and commit**

Run: `task ci`
Expected: exit 0.

```bash
git add src/subagent/discover.zig src/subagent/subagent.zig src/ui/load.zig src/cli/ask_cmd.zig src/ui/test_ui.zig src/ui/agent_test.zig src/cli/ask_test.zig src/cli/help.zig docs/agents.md
git commit -m "fix(agents): --agent's model wins over a resumed session's unless --model; .cx/agents at \$HOME is read once (C1 R10, R26)

Claude-Session: https://claude.ai/code/session_013kg9L3isTJdk8x68gw6yuv"
```

---


### Task 7: A task id is a duplicate only within one reply; a cut-off final step is capped

**Implements:** R27, R28

**Files:**
- Modify: `src/tools/tool.zig` — `Spawner`: new field `beginReplyFn`, new method `beginReply`
- Modify: `src/agent/loop.zig` — `runBatch` (calls `beginReply` first); `runStep` (the `const results = if (cut_off) |why| …` expression sets `result.capped` on a final step)
- Modify: `src/subagent/runner.zig` — `Pending.reply`, `Runner.reply`, new `fn beginReply`, `Runner.init` (sets `.beginReplyFn`), `prepare` (stores the reply number), `has`, `take`
- Modify: `src/subagent/task_tool.zig` — `same_id_text`
- Test: `src/agent/loop_task_test.zig` (`FakeSpawner` gains `begun`, `begun_at`, `beginReply`), `src/subagent/runner_test.zig`

**Interfaces:**
- Consumes:
  - `tools.Spawner` (`src/tools/tool.zig`): `ctx: *anyopaque`, `prepareFn: *const fn (ctx: *anyopaque, arena: std.mem.Allocator, call: chat.ToolCall) error{OutOfMemory}!?[]const u8`, `runFn`, `nobodyAnsweredFn`, `finishedFn: *const fn (ctx: *anyopaque, call_id: []const u8) void`, `startable: []const []const u8 = &.{}`; methods `prepare`, `run`, `nobodyAnswered`, `finished`.
  - `pub fn runBatch(t: *Turn, calls: []const chat.ToolCall, result: *TurnResult) ![]chat.ToolResult` (`src/agent/loop.zig`); `TurnResult.capped: bool = false`; `fixedResults(t, calls, status, text)`; `final_step_text`.
  - `Runner` (`src/subagent/runner.zig`): `mutex: std.Io.Mutex`, `pending: [defs.max_tasks_per_turn]Pending`, `pending_len: usize`, `slots: TaskSlots`; `fn has(r: *Runner, call_id: []const u8) bool`; `fn take(r: *Runner, call_id: []const u8) ?Pending`; `TaskSlots.forget(s: *TaskSlots, io: std.Io, ticket: u32) void` (idempotent).
  - Tests: `LoopHarness.init(script: []const u8, max_steps: u32, tools: []const tools.Tool) !*LoopHarness`; runner_test's `Rig.init(script, max_steps)`, `Rig.attach(parent) !*agent.Turn`, `Rig.results()`, `taskCall(description, prompt, name)`, `has(hay, needle)`; `agent.loop.context(t: *Turn, arena: std.mem.Allocator) tools.Context`; the fake provider's `"finish":"length"` cuts a reply off, and `"match"` picks a step by the last user message.
- Produces:
  - `tools.Spawner.beginReplyFn: ?*const fn (ctx: *anyopaque) void = null`;
  - `pub fn beginReply(self: Spawner) void` (nothing when `beginReplyFn` is null);
  - `task_tool.same_id_text = "not run: another task call in this reply has the same call id"`.

- [ ] **Step 1: Write the failing tests**

In `src/agent/loop_task_test.zig`, give `FakeSpawner` two fields after `finished: u32 = 0,`:

```zig
    /// C1 R27: `beginReply` calls, and the count each `prepare` saw (in prepare order).
    begun: u32 = 0,
    begun_at: [8]u32 = undefined,
```

replace its `prepare` with:

```zig
    fn prepare(ctx: *anyopaque, arena: std.mem.Allocator, call: chat.ToolCall) error{OutOfMemory}!?[]const u8 {
        const self = of(ctx);
        if (self.prepared < self.begun_at.len) self.begun_at[self.prepared] = self.begun;
        self.prepared += 1;
        if (std.mem.indexOf(u8, call.args_json, "\"nope\"") != null) return try arena.dupe(u8, "no agent named \"nope\"; available: explore");
        return null;
    }

    fn beginReply(ctx: *anyopaque) void {
        of(ctx).begun += 1;
    }
```

and its `spawner` with:

```zig
    fn spawner(self: *FakeSpawner, startable: []const []const u8) tools.Spawner {
        return .{ .ctx = self, .prepareFn = prepare, .runFn = run, .nobodyAnsweredFn = nobodyAnswered, .finishedFn = finish, .beginReplyFn = beginReply, .startable = startable };
    }
```

Append to `src/agent/loop_task_test.zig`:

```zig
test "C1 R27: runBatch begins a reply once, before it prepares that reply's task calls" {
    const h = try LoopHarness.init(
        "{\"tool_calls\":[{\"name\":\"task\",\"args\":{\"description\":\"a\",\"prompt\":\"x\",\"agent\":\"explore\"}},{\"name\":\"task\",\"args\":{\"description\":\"b\",\"prompt\":\"y\",\"agent\":\"explore\"}}]}\n" ++
            "{\"tool_calls\":[{\"name\":\"task\",\"args\":{\"description\":\"c\",\"prompt\":\"z\",\"agent\":\"explore\"}}]}\n" ++
            "{\"text\":\"done\"}\n",
        10,
        &list,
    );
    defer h.deinit();
    var fs: FakeSpawner = .{};
    const t = h.turn();
    t.spawner = fs.spawner(explore);
    const r = try loop.runTurn(t, "go");
    try std.testing.expectEqual(loop.TurnResult.Status.done, r.status);
    try std.testing.expectEqual(@as(u32, 2), fs.begun);
    try std.testing.expectEqual(@as(u32, 3), fs.prepared);
    // Both calls of the first reply were prepared after the first `beginReply`, the third after
    // the second.
    try std.testing.expectEqualSlices(u32, &.{ 1, 1, 2 }, fs.begun_at[0..3]);
}

test "C1 R28: a final step whose reply is cut off while it calls tools is capped" {
    const h = try LoopHarness.init("{\"tool_calls\":[{\"name\":\"probe\",\"args\":{\"n\":0}}],\"finish\":\"length\"}\n", 1, &list);
    defer h.deinit();
    const r = try loop.runTurn(h.turn(), "go");
    try std.testing.expect(r.capped);
    try std.testing.expectEqual(loop.TurnResult.Status.done, r.status);
    const rs = try results(h);
    try std.testing.expectEqual(@as(usize, 1), rs.len);
    try std.testing.expectEqual(chat.ToolStatus.failed, rs[0].status);
    try std.testing.expect(std.mem.startsWith(u8, rs[0].content, "not run: the reply was cut off before its end"));
}
```

Append to `src/subagent/runner_test.zig`:

```zig
test "C1 R27: a task id is a duplicate only within one reply; a later reply may use it again" {
    const r = try Rig.init("{\"match\":\"job-1\",\"text\":\"one ran\"}\n{\"match\":\"job-2\",\"text\":\"two ran\"}\n", 10);
    defer r.deinit();
    const t = try r.attach("build");
    const s = t.spawner.?;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var ctx = agent.loop.context(t, a);
    ctx.call_id = "t1";
    // Reply 1: `t1` runs; a second `t1` in the same reply is refused.
    s.beginReply();
    try std.testing.expectEqual(null, try s.prepare(a, .{ .id = "t1", .name = "task", .args_json = "{\"description\":\"One\",\"prompt\":\"job-1\",\"agent\":\"small\"}" }));
    try std.testing.expectEqualStrings(task_tool.same_id_text, (try s.prepare(a, .{ .id = "t1", .name = "task", .args_json = "{\"description\":\"Dup\",\"prompt\":\"job-1 again\",\"agent\":\"small\"}" })).?);
    try std.testing.expect(std.mem.endsWith(u8, (try s.run(&ctx)).text, "\nstatus: done\n\none ran"));
    s.finished("t1");
    // Reply 2: `t1` again runs its own child.
    s.beginReply();
    try std.testing.expectEqual(null, try s.prepare(a, .{ .id = "t1", .name = "task", .args_json = "{\"description\":\"Two\",\"prompt\":\"job-2\",\"agent\":\"small\"}" }));
    try std.testing.expect(std.mem.endsWith(u8, (try s.run(&ctx)).text, "\nstatus: done\n\ntwo ran"));
    s.finished("t1");
}

test "C1 R27: a call of an earlier reply that never ran is not taken by a later call with its id" {
    const r = try Rig.init("{\"match\":\"job-1\",\"text\":\"one ran\"}\n{\"match\":\"job-2\",\"text\":\"two ran\"}\n", 10);
    defer r.deinit();
    const t = try r.attach("build");
    const s = t.spawner.?;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    // Reply 1 prepares `t1` (ticket 0), which never runs and is never reported finished.
    s.beginReply();
    try std.testing.expectEqual(null, try s.prepare(a, .{ .id = "t1", .name = "task", .args_json = "{\"description\":\"One\",\"prompt\":\"job-1\",\"agent\":\"small\"}" }));
    s.beginReply();
    try std.testing.expectEqual(null, try s.prepare(a, .{ .id = "t1", .name = "task", .args_json = "{\"description\":\"Two\",\"prompt\":\"job-2\",\"agent\":\"small\"}" }));
    // Ticket 0 will never ask for its slot: ticket 1 must not wait for it.
    r.runner.slots.forget(r.h.io, 0);
    var ctx = agent.loop.context(t, a);
    ctx.call_id = "t1";
    try std.testing.expect(std.mem.endsWith(u8, (try s.run(&ctx)).text, "\nstatus: done\n\ntwo ran"));
    s.finished("t1");
    // `deinit` closes reply 1's session, which nothing took.
}

test "C1 R28: a child whose final step's reply is cut off while it calls tools reports step limit" {
    const r = try Rig.init(
        "{\"tool_calls\":[" ++ taskCall("Cut", "job-c", "small") ++ "]}\n" ++
            "{\"match\":\"job-c\",\"tool_calls\":[{\"name\":\"glob\",\"args\":{\"pattern\":\"*\"}}]}\n" ++
            "{\"match\":\"job-c\",\"tool_calls\":[{\"name\":\"glob\",\"args\":{\"pattern\":\"*\"}}],\"finish\":\"length\"}\n" ++
            "{\"text\":\"all done\"}\n",
        2,
    );
    defer r.deinit();
    const res = try agent.runTurn(try r.attach("build"), "go");
    try std.testing.expectEqual(agent.TurnResult.Status.done, res.status);
    const got = try r.results();
    try std.testing.expect(has(got[0], "\nstatus: step limit\n\n" ++ task_tool.no_final_text));
}
```

- [ ] **Step 2: Run the tests to verify they fail**

Run: `zig build test -Dtest-filter="C1 R27" --summary failures`
Expected: FAIL to compile: `error: no field named 'beginReplyFn' in struct 'tools.tool.Spawner'` (and `no field or member function named 'beginReply'`).

Run: `zig build test -Dtest-filter="C1 R28" --summary failures`
Expected: FAIL to compile, with the same error: the R28 tests are in the same files. After Step 3 alone (before Step 4) the same command compiles and FAILS both R28 tests: the loop test at `try std.testing.expect(r.capped);`, the runner test at the `status: step limit` check (the child reports `status: done`).

- [ ] **Step 3: Add `Spawner.beginReplyFn`**

In `src/tools/tool.zig`, in `Spawner`, between `finishedFn` and `startable`, add:

```zig
    /// C1 R27: called by `agent.loop.runBatch` once per model reply, before it prepares any of
    /// that reply's calls. Null: the whole turn counts as one reply.
    beginReplyFn: ?*const fn (ctx: *anyopaque) void = null,
```

and after `pub fn finished(…)`:

```zig
    pub fn beginReply(self: Spawner) void {
        if (self.beginReplyFn) |f| f(self.ctx);
    }
```

- [ ] **Step 4: Call it in `runBatch`, and cap a cut-off final step**

In `src/agent/loop.zig`, make the first statement of `runBatch`'s body:

```zig
    // C1 R27: a `task` call id is a duplicate only among the calls of this reply.
    if (t.spawner) |s| s.beginReply();
```

In `runStep`, replace the first branch of the `const results = …` expression:

```zig
    const results = if (cut_off) |why|
        try fixedResults(t, msg.tool_calls, .failed, try ha.print("not run: the reply was cut off before its end ({s}), so this call may be incomplete; call again, with less in one reply", .{why}))
    else if (final) final: {
```

with:

```zig
    const results = if (cut_off) |why| cut: {
        // C1 R28: the step cap came while the model still calls tools, also in a reply cut off.
        if (final) result.capped = true;
        break :cut try fixedResults(t, msg.tool_calls, .failed, try ha.print("not run: the reply was cut off before its end ({s}), so this call may be incomplete; call again, with less in one reply", .{why}));
    } else if (final) final: {
```

(The rest of the expression stays.)

- [ ] **Step 5: Number the replies in the runner**

In `src/subagent/runner.zig`, add to `Pending` after `taken: bool = false,`:

```zig
    /// C1 R27: the parent's reply that prepared it (`Runner.reply` then).
    reply: u32 = 0,
```

Add to `Runner` after `pending_len: usize = 0,`:

```zig
    /// C1 R27: the parent's current reply, counted by `beginReply`; under `mutex`.
    reply: u32 = 0,
```

In `Runner.init`, in the `turn.spawner = .{ … }` literal, after `.finishedFn = finished,` add:

```zig
            .beginReplyFn = beginReply,
```

After `fn nobodyAnswered`, add:

```zig
    /// C1 R27: a new model reply of the parent turn; `has`, `take` and `finished` see only its
    /// calls from here on. Entries of earlier replies stay until `deinit`.
    fn beginReply(ctx: *anyopaque) void {
        const r = of(ctx);
        r.mutex.lockUncancelable(r.io);
        defer r.mutex.unlock(r.io);
        r.reply += 1;
    }
```

At the end of `prepare`, replace:

```zig
        r.pending[r.pending_len] = p;
        r.pending[r.pending_len].ticket = r.slots.take(r.io);
```

with:

```zig
        r.pending[r.pending_len] = p;
        r.pending[r.pending_len].ticket = r.slots.take(r.io);
        r.pending[r.pending_len].reply = r.reply;
```

Replace `has` and `take` with:

```zig
    /// Whether a call of the current reply was prepared with `call_id`, run or not (C1 R27).
    fn has(r: *Runner, call_id: []const u8) bool {
        r.mutex.lockUncancelable(r.io);
        defer r.mutex.unlock(r.io);
        for (r.pending[0..r.pending_len]) |p| if (p.reply == r.reply and std.mem.eql(u8, p.call_id, call_id)) return true;
        return false;
    }

    /// The prepared call `call_id` of the current reply, now owned by the caller (who closes its
    /// session). C1 R27: an untaken call of an earlier reply is never given out.
    fn take(r: *Runner, call_id: []const u8) ?Pending {
        r.mutex.lockUncancelable(r.io);
        defer r.mutex.unlock(r.io);
        for (r.pending[0..r.pending_len]) |*p| if (!p.taken and p.reply == r.reply and std.mem.eql(u8, p.call_id, call_id)) {
            p.taken = true;
            return p.*;
        };
        return null;
    }
```

(`finished` goes through `take`, so it matches only the current reply too. `deinit` still closes every untaken entry of every reply.)

In `src/subagent/task_tool.zig`, replace `same_id_text`:

```zig
pub const same_id_text = "not run: another task call in this reply has the same call id";
```

(`docs/agents.md:136` already says "a second call with the same call id in one reply does not run".)

- [ ] **Step 6: Run the tests to verify they pass**

Run: `zig build test -Dtest-filter="C1 R27" --summary failures`
Expected: PASS.
Run: `zig build test -Dtest-filter="C1 R28" --summary failures`
Expected: PASS.
Run: `zig build test -Dtest-filter="M3b R" --summary failures`
Expected: PASS (among them "M3b R22: a second call with the same id is refused: no ticket, no session", which calls no `beginReply` and so stays in reply 0, and "M3b R22: [probe, task, task, probe] …", whose log the new `beginReply` does not touch).

- [ ] **Step 7: Check the sizes**

Run: `wc -l src/agent/loop.zig src/subagent/runner.zig src/agent/loop_task_test.zig src/subagent/runner_test.zig`
Expected: about 803, 412, 250 and 765; all under 1,500.

- [ ] **Step 8: Run `task ci` and commit**

Run: `task ci`
Expected: exit 0.

```bash
git add src/tools/tool.zig src/agent/loop.zig src/subagent/runner.zig src/subagent/task_tool.zig src/agent/loop_task_test.zig src/subagent/runner_test.zig
git commit -m "fix(subagent): a task call id is a duplicate only within one reply; a final step cut off while calling tools is capped (C1 R27, R28)

Claude-Session: https://claude.ai/code/session_013kg9L3isTJdk8x68gw6yuv"
```

---
### Task 8: Ctrl-O caps, arrows on the trust question, picker titles that wrap

**Implements:** R11, R12, R13

**Files:**
- Modify: `src/ui/app.zig` — new top-level `max_output_shown_bytes`, `max_output_rows`, `fn utf8Head`; `App.output`; `App.listKey` (the `.open` prong); `App.frame` (the `.list` height)
- Modify: `src/ui/run.zig` — new top-level `pub const Stored`, `pub fn readStored`; `Ui.readOutput` uses it
- Modify: `src/ui/picker.zig` — new import `wrap_mod`; `Picker.rows`; new `fn head`, `pub fn titleRows`
- Test: `src/ui/app_test.zig`, `src/ui/run_test.zig`, `src/ui/picker.zig` (its test section), `src/ui/extension_test.zig` (two `trust_title[0..50]` checks, a new R12 test, and "R7: Don't trust, and a question closed without an answer")

**Interfaces:**
- Consumes:
  - `wrap_mod.wrapSome(arena: std.mem.Allocator, spans: []const Span, opts: Options, max: usize) !Some` with `Some = struct { rows: []const Row, more: usize }` (`more`: the rows only counted; `max` needs `.mode = .exact`); `wrap_mod.wrap(arena, spans, opts) ![]const Row` (always at least one row, each at most `opts.width` columns; `.words` mode breaks at spaces).
  - `App.output(app: *App, bytes: []const u8, size: u64) !void`; `App.noteFmt(app, comptime fmt, args, s: style.Style) !void`; `App.add(app, kind: Kind, rows: []const Row) !void`; `App.width(app) usize` (`size.cols - 1`); `App.frameSeen(app, now)` sets `list.seen = shows_list` and `seen_at` once; `App.list.?.early_at: i64`; `prompt_mod.guard_ms`.
  - `session.Session.putBlob(self, bytes: []const u8) ![]const u8`, `readBlob(self, gpa, handle, offset: usize, limit: usize) ![]u8`, `blobSize(self, handle) !u64`.
  - `Picker.rows(p: *const Picker, arena: std.mem.Allocator, width: usize, max_rows: usize) ![]const Row`; `listRows(arena, items, selected, width, max_rows) ![]const Row`; `cut(arena, spans, width) !Row`.
  - Tests: `test_ui.Harness` (`init()` is 60×20; `typed`, `event`, `has`, `screen`, `action`, `transcript`, `now`), `test_ui.TestUi.init(script) !*TestUi`, `runtime.Conversation.start(&store, root, .{ .new = "fake/m" }, &diag)`, `ext.trust_title` (61 columns: `"Trust this project's hooks, MCP servers and language servers?"`), `extension_test`'s `project`, `App.askTrust(&project, &.{}, &.{})`.
- Produces:
  - `app.max_output_shown_bytes: usize = 256 * 1024`, `app.max_output_rows: usize = 2000`;
  - `run.Stored = struct { bytes: []u8, size: u64 }`, `pub fn readStored(gpa: std.mem.Allocator, sess: *session.Session, handle: []const u8) !Stored` (the caller frees `bytes`);
  - `pub fn titleRows(p: *const Picker, arena: std.mem.Allocator, width: usize) !usize`.

- [ ] **Step 1: Write the failing tests**

Append to `src/ui/app_test.zig`:

```zig
test "C1 R11: Ctrl-O wraps the first 256 KiB of an output and prints at most 2000 rows" {
    var h = Harness.init();
    defer h.deinit();
    // Every line fits one row: "  " and 83 columns in 99.
    h.app.size = .{ .cols = 100, .rows = 20 };
    try h.app.loaded("fake/m", h.now);
    try h.event(.{ .tool_end = .{ .id = "1", .handle = "b0123456789abcdef", .card = .{ .name = "shell", .arg = "ls", .status = .ok, .elapsed_ms = 1, .content = "cut" } } });
    _ = h.action(); // nothing asked yet; keeps the queue empty
    const line = shared.text.repeat("x", 83) ++ "\n";
    // 100,000 lines, 8,400,000 bytes, as `Ui.readOutput` would pass them before C1.
    const big = try std.testing.allocator.alloc(u8, 100_000 * line.len);
    defer std.testing.allocator.free(big);
    for (0..100_000) |i| @memcpy(big[i * line.len ..][0..line.len], line);
    try h.app.output(big, big.len);
    _ = try h.screen();
    // 262,144 bytes are 3,120 whole lines and 64 bytes of the next: 3,121 rows, 2,000 printed.
    try std.testing.expectEqual(@as(usize, 2000), std.mem.count(u8, h.transcript.items, "  " ++ shared.text.repeat("x", 83) ++ "\n"));
    try std.testing.expect(std.mem.endsWith(u8, h.transcript.items, "only the first 2000 rows are shown; 1121 more rows\nonly the first 262144 of 8400000 bytes are shown\n"));
    // A short output prints all its rows and no note.
    try h.event(.{ .tool_end = .{ .id = "2", .handle = null, .card = .{ .name = "shell", .arg = "ls", .status = .ok, .elapsed_ms = 1, .content = "a\nb" } } });
    try h.typed("\x0f");
    _ = try h.screen();
    try std.testing.expect(std.mem.endsWith(u8, h.transcript.items, "output of shell  ls:\n  a\n  b\n"));
}

test "C1 R11: a cut inside a UTF-8 character moves back to its start" {
    var h = Harness.init();
    defer h.deinit();
    try h.app.loaded("fake/m", h.now);
    try h.event(.{ .tool_end = .{ .id = "1", .handle = "b0123456789abcdef", .card = .{ .name = "shell", .arg = "ls", .status = .ok, .elapsed_ms = 1, .content = "cut" } } });
    _ = h.action();
    // 262,143 bytes of "a", then "é" (2 bytes): byte 262,144 is inside the "é".
    const big = try std.testing.allocator.alloc(u8, app_mod.max_output_shown_bytes + 1);
    defer std.testing.allocator.free(big);
    @memset(big, 'a');
    @memcpy(big[app_mod.max_output_shown_bytes - 1 ..], "é");
    try h.app.output(big, big.len);
    _ = try h.screen();
    try std.testing.expect(std.mem.endsWith(u8, h.transcript.items, "only the first 262143 of 262145 bytes are shown\n"));
    try std.testing.expect(std.mem.indexOf(u8, h.transcript.items, "é") == null);
}
```

Append to `src/ui/run_test.zig`:

```zig
test "C1 R11: a stored output is read up to 256 KiB, with its whole size" {
    const gpa = std.testing.allocator;
    const t = try TestUi.init("");
    defer t.deinit();
    const ui = &t.ui;
    var diag: runtime.conversation.Diag = .{};
    ui.conv = try runtime.Conversation.start(&ui.rt.?.store, ui.rt.?.root, .{ .new = "fake/m" }, &diag);
    const blob = try gpa.alloc(u8, 1 << 20);
    defer gpa.free(blob);
    @memset(blob, 'a');
    const handle = try ui.conv.?.sess.putBlob(blob);
    const got = try run_mod.readStored(gpa, ui.conv.?.sess, handle);
    defer gpa.free(got.bytes);
    try std.testing.expectEqual(@as(usize, 256 * 1024), got.bytes.len);
    try std.testing.expectEqual(@as(u64, 1 << 20), got.size);
}
```

Append to `src/ui/extension_test.zig`:

```zig
test "C1 R12: Up or Down on the trust question is an early key: Enter right after it does not answer" {
    // Up: "Trust" is chosen; Down: back to "Don't trust".
    for ([_]struct { keys: []const u8, chosen: []const u8, trust: bool }{
        .{ .keys = "\x1b[A", .chosen = "❯ Trust", .trust = true },
        .{ .keys = "\x1b[A\x1b[B", .chosen = "❯ Don't trust", .trust = false },
    }) |c| {
        var h = Harness.init();
        defer h.deinit();
        try h.app.askTrust(&project, &.{}, &.{});
        try h.app.loaded("fake/m", h.now);
        try h.has("❯ Don't trust");
        h.now += 5000; // long after the question came
        try h.typed(c.keys);
        try h.has(c.chosen); // a frame showed the row
        h.now += 10;
        try h.typed("\r");
        try expect(h.action() == null);
        // The early Enter moved the guard on.
        try std.testing.expectEqual(h.now, h.app.list.?.early_at);
        h.now += prompt_mod.guard_ms;
        try h.typed("\r");
        const a = h.action().?;
        try expect(a == .trust and a.trust == c.trust);
    }
}

test "C1 R13: the trust question shows its whole title in a 40-column window" {
    var h = Harness.init();
    defer h.deinit();
    try h.app.askTrust(&project, &.{}, &.{});
    try h.app.loaded("fake/m", h.now);
    h.app.size = .{ .cols = 40, .rows = 20 };
    // 39 columns: the title breaks at the space after "servers", which the break takes.
    try h.has(ext.trust_title[0..39] ++ "\n" ++ ext.trust_title[40..]);
    try h.has("❯ Don't trust");
    try h.has("  Trust\n");
}
```

Append to the tests of `src/ui/picker.zig` (after "R27: every match can be reached, best first"):

```zig
fn rowText(a: std.mem.Allocator, r: Row) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (r.spans) |s| try out.appendSlice(a, s.text);
    return out.items;
}

test "C1 R13: a title wider than the window wraps, and the list keeps the other rows" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const title = "Trust this project's hooks, MCP servers and language servers?"; // 61 columns
    var p = try Picker.init(std.testing.allocator, title, &.{ .{ .label = "Trust" }, .{ .label = "Don't trust" } });
    defer p.deinit();
    p.filters = false;
    try std.testing.expectEqual(@as(usize, 2), try p.titleRows(a, 40));
    const all = try p.rows(a, 40, 8);
    try std.testing.expectEqual(@as(usize, 4), all.len);
    for (all) |r| try std.testing.expect(r.cols <= 40);
    const both = try std.mem.concat(a, u8, &.{ try rowText(a, all[0]), try rowText(a, all[1]) });
    var words = std.mem.tokenizeScalar(u8, title, ' ');
    while (words.next()) |w| try std.testing.expect(std.mem.indexOf(u8, both, w) != null);
    try std.testing.expect(std.mem.startsWith(u8, try rowText(a, all[1]), "and language servers?"));
    try std.testing.expectEqualStrings("❯ Trust", try rowText(a, all[2]));
    try std.testing.expectEqualStrings("  Don't trust", try rowText(a, all[3]));
    // Three rows: two for the title, one for the list.
    const three = try p.rows(a, 40, 3);
    try std.testing.expectEqual(@as(usize, 3), three.len);
    try std.testing.expectEqualStrings("❯ Trust", try rowText(a, three[2]));
    // One row: the title's first, at least.
    const one = try p.rows(a, 40, 1);
    try std.testing.expectEqual(@as(usize, 1), one.len);
    try std.testing.expect(std.mem.startsWith(u8, try rowText(a, one[0]), "Trust this project's"));
}
```

- [ ] **Step 2: Run the tests to verify they fail**

Run: `zig build test -Dtest-filter="C1 R11" --summary failures`
Expected: FAIL to compile: `root source file struct 'ui.run' has no member named 'readStored'` and `… 'ui.app' has no member named 'max_output_shown_bytes'`.
Run: `zig build test -Dtest-filter="C1 R13" --summary failures`
Expected: FAIL to compile: `no field or member function named 'titleRows' in 'ui.picker.Picker'` (the files are compiled as one test binary, so every filter fails to compile until Steps 3–5 are in).

- [ ] **Step 3: Cap Ctrl-O (R11)**

In `src/ui/app.zig`, after `const max_picker_rows = 10;`, add:

```zig
/// C1 R11: Ctrl-O wraps at most this much of an output (`Ui.readOutput` reads no more of a
/// stored one), and prints at most this many of the rows that gives.
pub const max_output_shown_bytes: usize = 256 * 1024;
pub const max_output_rows: usize = 2000;

/// C1 R11: the first `max` bytes of `bytes`, moved back to the start of a UTF-8 character that
/// the cut would split. Before sanitising.
fn utf8Head(bytes: []const u8, max: usize) []const u8 {
    if (bytes.len <= max) return bytes;
    var n = max;
    while (n > 0 and n + 3 > max and (bytes[n] & 0xC0) == 0x80) n -= 1;
    return bytes[0..n];
}
```

Replace `App.output` with:

```zig
    /// Prints the output of the last call; `size` is what the session has of it. C1 R11: wraps
    /// at most `max_output_shown_bytes` of it, and prints at most `max_output_rows` rows.
    pub fn output(app: *App, bytes: []const u8, size: u64) !void {
        const l = if (app.last_call) |*l| l else return;
        const a = app.out.allocator();
        try app.noteFmt("output of {s}:", .{l.title}, .{ .bold = true });
        const shown = utf8Head(bytes, max_output_shown_bytes);
        const text = std.mem.trimEnd(u8, try shared.sanitize.strip(a, shown), "\n");
        const got = try wrap_mod.wrapSome(a, &.{.{ .text = if (text.len > 0) text else "(none)" }}, .{
            .width = app.width(),
            .first = &.{.{ .text = "  " }},
            .rest = &.{.{ .text = "  " }},
            .mode = .exact,
        }, max_output_rows);
        try app.add(.note, got.rows);
        if (got.more > 0) try app.noteFmt("only the first {d} rows are shown; {d} more rows", .{ max_output_rows, got.more }, .{ .fg = .yellow });
        if (size > shown.len) try app.noteFmt("only the first {d} of {d} bytes are shown", .{ shown.len, size }, .{ .fg = .yellow });
    }
```

In `src/ui/run.zig`, add at top level (after the `Ui` struct, before the next top-level declaration that follows it):

```zig
/// C1 R11: what Ctrl-O gets of a stored output.
pub const Stored = struct { bytes: []u8, size: u64 };

/// C1 R11: at most `app.max_output_shown_bytes` of stored output `handle`, and its whole size.
/// The caller frees `bytes`.
pub fn readStored(gpa: std.mem.Allocator, sess: *session.Session, handle: []const u8) !Stored {
    const size = try sess.blobSize(handle);
    const most = app_mod.max_output_shown_bytes;
    var all: std.ArrayList(u8) = .empty;
    errdefer all.deinit(gpa);
    while (all.items.len < @min(size, most)) {
        const part = try sess.readBlob(gpa, handle, all.items.len, most - all.items.len);
        defer gpa.free(part);
        if (part.len == 0) break;
        try all.appendSlice(gpa, part);
    }
    return .{ .bytes = try all.toOwnedSlice(gpa), .size = size };
}
```

Replace `Ui.readOutput` with:

```zig
    fn readOutput(ui: *Ui, handle: []const u8) !void {
        const sess = (ui.conv orelse return ui.failure(unreadable, error.NoSession)).sess;
        const got = readStored(ui.o.gpa, sess, handle) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            // A cancel is never turned into a note: it goes on to the loop.
            error.Canceled => return error.Canceled,
            else => return ui.failure(unreadable, e),
        };
        defer ui.o.gpa.free(got.bytes);
        try ui.app.output(got.bytes, got.size);
    }
```

Run: `grep -n "bridge.max_output_bytes" src/ui/run.zig`
Expected: no output (the 8 MiB read is gone; `bridge.max_output_bytes` stays for the cards).

- [ ] **Step 4: Arrows are early keys on the trust question (R12)**

In `App.listKey`, replace the `.open` prong:

```zig
            .open => l.seen = false, // another row may be the chosen one now
```

with:

```zig
            .open => {
                l.seen = false; // another row may be the chosen one now
                // C1 R12: on the trust question an arrow is an early key: an Enter or Tab within
                // `guard_ms` after it does not answer.
                if (l.of == .trust and (k.code == .up or k.code == .down)) l.early_at = now;
            },
```

- [ ] **Step 5: Picker titles wrap (R13)**

In `src/ui/picker.zig`, add after `const Row = @import("wrap.zig").Row;`:

```zig
const wrap_mod = @import("wrap.zig");
```

Replace `Picker.rows` with:

```zig
    /// The title with the filter, then items around the chosen one: at most `max_rows` in all.
    /// C1 R13: the title wraps, and takes at most `max_rows - 1` rows (at least 1).
    pub fn rows(p: *const Picker, arena: std.mem.Allocator, width: usize, max_rows: usize) ![]const Row {
        if (max_rows == 0) return &.{};
        var out: std.ArrayList(Row) = .empty;
        const title = try p.head(arena, width);
        const title_rows = @min(title.len, @max(max_rows - 1, 1));
        try out.appendSlice(arena, title[0..title_rows]);
        const left = max_rows - title_rows;
        const labels = try arena.alloc(Item, p.matches.items.len);
        for (p.matches.items, labels) |m, *l| l.* = p.items[m];
        if (labels.len == 0 and left > 0) try out.append(arena, try cut(arena, &.{.{ .text = "  no match", .style = .{ .fg = .gray } }}, width));
        try out.appendSlice(arena, try listRows(arena, labels, p.selected, width, left));
        return out.items;
    }

    /// C1 R13: how many rows the whole title takes at `width`.
    pub fn titleRows(p: *const Picker, arena: std.mem.Allocator, width: usize) !usize {
        return (try p.head(arena, width)).len;
    }

    /// The title and the filter, wrapped at `width`.
    fn head(p: *const Picker, arena: std.mem.Allocator, width: usize) ![]const Row {
        const typed = if (p.filter.items.len > 0) p.filter.items else if (p.filters) "type to filter" else "";
        return wrap_mod.wrap(arena, &.{
            .{ .text = p.title, .style = .{ .bold = true } },
            .{ .text = "  " },
            .{ .text = typed, .style = if (p.filter.items.len > 0) .{} else .{ .fg = .gray } },
        }, .{ .width = width });
    }
```

(With no match, `listRows` of no items gives no rows, as before.)

In `App.frame`, so that the list asks for the rows its title takes, replace in the `view.fit(.{ … })` literal:

```zig
            .list = if (app.prompt != null) 0 else if (app.list) |*l| @min(@max(l.picker.matches.items.len, 1) + 1, max_picker_rows) else app.complete.len,
```

with:

```zig
            .list = if (app.prompt != null) 0 else if (app.list) |*l| @min(@max(l.picker.matches.items.len, 1) + try l.picker.titleRows(arena, w), max_picker_rows) else app.complete.len,
```

(`app.shows_list = h.list > 1` stays right: with 2 rows or more, the title takes at most `h.list - 1`, so at least one item is shown.)

In `src/ui/extension_test.zig`, the two lines

```zig
    try h.has(ext.trust_title[0..50]); // the title is wider than the harness
```

(in "R7: the trust question waits for its answer, and so does a message typed before it" and in "R9: /hooks lists the hooks, and its question starts at the current answer") become:

```zig
    // C1 R13: the whole title, wrapped at 59 columns.
    try h.has(ext.trust_title[0..53] ++ "\n" ++ ext.trust_title[53..]);
```

(At 59 columns the title breaks after the space that follows "language" (byte 52): the space fits, so it ends the first row, and the second row is `servers?  `.)

In "R7: Don't trust, and a question closed without an answer", the arrows now move the guard on (C1 R12): in the `if (keys.len > 1)` branch, replace

```zig
            _ = try h.screen();
            try h.typed("\r");
            const a = h.action().?;
```

with:

```zig
            _ = try h.screen();
            h.now += prompt_mod.guard_ms; // C1 R12: the arrows were early keys
            try h.typed("\r");
            const a = h.action().?;
```

- [ ] **Step 6: Run the tests to verify they pass**

Run: `zig build test -Dtest-filter="C1 R11" --summary failures`
Expected: PASS.
Run: `zig build test -Dtest-filter="C1 R12" --summary failures`
Expected: PASS.
Run: `zig build test -Dtest-filter="C1 R13" --summary failures`
Expected: PASS.

Check that R12's test fails without its fix: put back `.open => l.seen = false,` for a moment.
Run: `zig build test -Dtest-filter="C1 R12" --summary failures`
Expected: FAIL at `try expect(h.action() == null);` (the Enter 10 ms after the arrow answered). Restore Step 4's prong.

Run: `zig build test -Dtest-filter="R7" --summary failures`
Expected: PASS (the M2c trust tests, the R7 TestUi tests that press an arrow and answer `guard_ms` later, and "R27: filtering, moving and choosing", whose title "model  type to filter" now takes 2 of its 3 rows at width 10 and still leaves `b/three`, the chosen item, in `rows[2]`).
Run: `zig build test -Dtest-filter="R27: never more rows" --summary failures`
Expected: PASS.
Run: `zig build test -Dtest-filter="R16, R20" --summary failures`
Expected: PASS (Ctrl-O of a short output unchanged).

- [ ] **Step 7: Check the sizes**

Run: `wc -l src/ui/app.zig src/ui/run.zig src/ui/picker.zig src/ui/app_test.zig src/ui/run_test.zig src/ui/extension_test.zig`
Expected: about 1,327, 1,110, 395, 705, 600 and 835; `app.zig` and `run.zig` stay under 1,400.

- [ ] **Step 8: Run `task ci` and commit**

Run: `task ci`
Expected: exit 0. If an e2e test of a list in a narrow window fails because a title now wraps, the screen dump names it; fix its expected text to the wrapped rows (no e2e test checks a cut title at 0b25062: the trust title is checked whole only at 80 columns, where it fits).

```bash
git add src/ui/app.zig src/ui/run.zig src/ui/picker.zig src/ui/app_test.zig src/ui/run_test.zig src/ui/extension_test.zig
git commit -m "fix(ui): Ctrl-O wraps 256 KiB and prints 2000 rows at most; arrows are early keys on the trust question; picker titles wrap (C1 R11, R12, R13)

Claude-Session: https://claude.ai/code/session_013kg9L3isTJdk8x68gw6yuv"
```

---

### Task 9: A used-up quota inside a Chat Completions stream, and Google's invalidate by token

**Implements:** R14, R15

**Files:**
- Modify: `src/gateway/event.zig` — `Failure` (new field `quota`), `Accumulator.add`'s `.failure` prong (copies `quota`)
- Modify: `src/gateway/protocols/openai_chat.zig` — `Wire` (`error` gets `code`, `type`), `Decoder.feed` (the `error` branch), new private `quotaCode`, the `openai_chat_decode` fuzz test
- Modify: `src/gateway/stream.zig` — `Attempt.decoderFailure`, the doc comment of `Attempt.rejectToken`; one new test
- Modify: `src/auth/google_cloud.zig` — `Tokens` (field `stale` goes, new field `rejected`), `Tokens.invalidate`, `Tokens.bearer`, new private `tokenHash`; existing tests call `invalidate` with a token
- Modify: `src/auth/credentials.zig` — `Credentials.invalidate`
- Test: `src/gateway/protocols/openai_chat.zig`, `src/gateway/stream.zig`, `src/gateway/stream_providers_test.zig`, `src/auth/google_cloud.zig`, `src/auth/credentials.zig`

**Interfaces:**
- Consumes:
  - `recovery.quota_codes` (`pub const quota_codes = [_][]const u8{ "insufficient_quota", "usage_limit_reached", "usage_not_included" };` in `src/gateway/recovery.zig`)
  - `event.Failure = struct { kind: ErrorKind, status: u16 = 0, message: []const u8 }`
  - `Attempt.failWith(att: *Attempt, f: Failed) error{AttemptFailed}`; `Failed = struct { kind: recovery.Kind, retry_after_ms: ?u64 = null, status: u16 = 0, report: ?event.ErrorKind = null, message: []const u8 = "" }`; `Attempt.redacted(att, text) ![]const u8`; `Attempt.create(gw, prov, hook, sink)`; `providers.resolve(id, model, null)`
  - `stream_testkit`: `Harness.init(script) !*Harness`, `Harness.provider(id, base_url)`, `Server.start(responses: []const Resp) !Server`, `Server.serve`, `Server.url(buf)`, `Server.served: std.atomic.Value(u32)`, `Recorder{ retries, failures }.tee(sink)`, `watchdog(io)`, `sseResponse(comptime body)`
  - `google_cloud.Tokens.init(deps, client_id, client_secret) Tokens`, `Tokens.bearer(self, io, arena, now_ms: i64) ![]const u8`, `Tokens.wipe(self)`; test helper `Slow{ io, calls, fail, reply }.deps()`
  - `Credentials.invalidate(self: *Credentials, provider_id: []const u8, token: []const u8) void`; test helper `FakeGoogle{ calls }`
- Produces:
  - `event.Failure.quota: bool = false` — set by a decoder when the stream's error names a used-up quota.
  - `google_cloud.Tokens.invalidate(self: *Tokens, token: []const u8) void` — lock-free; replaces `invalidate(self: *Tokens) void`.
  - `google_cloud.Tokens.rejected: std.atomic.Value(u64)` — the Wyhash of the rejected token, 0 for none.

- [ ] **Step 1: Write the failing tests**

Append to `src/gateway/protocols/openai_chat.zig`, before `test "fuzz: openai_chat_decode"`:

```zig
test "C1 R14: a quota code or type in a stream's error is a 429 quota failure; only strings count" {
    const gpa = std.testing.allocator;
    var acc = event.Accumulator.init(gpa);
    defer acc.deinit();
    try feedAll(gpa, &.{"{\"error\":{\"message\":\"m\",\"code\":\"insufficient_quota\"}}"}, &acc);
    try std.testing.expect(acc.failure.?.quota);
    try std.testing.expectEqual(event.ErrorKind.http_status, acc.failure.?.kind);
    try std.testing.expectEqual(@as(u16, 429), acc.failure.?.status);
    try std.testing.expectEqualStrings("m", acc.failure.?.message);
    try feedAll(gpa, &.{"{\"error\":{\"message\":\"m\",\"type\":\"usage_limit_reached\"}}"}, &acc);
    try std.testing.expect(acc.failure.?.quota);
    try std.testing.expectEqual(@as(u16, 429), acc.failure.?.status);
    // A number or a list is no code; the payload is still a plain stream error, not malformed.
    try feedAll(gpa, &.{"{\"error\":{\"message\":\"m\",\"code\":429,\"type\":[\"insufficient_quota\"]}}"}, &acc);
    try std.testing.expect(!acc.failure.?.quota);
    try std.testing.expectEqual(event.ErrorKind.http_status, acc.failure.?.kind);
    try std.testing.expectEqual(@as(u16, 500), acc.failure.?.status);
    // A message that only mentions a code does not count.
    try feedAll(gpa, &.{"{\"error\":{\"message\":\"insufficient_quota\",\"code\":\"server_error\"}}"}, &acc);
    try std.testing.expect(!acc.failure.?.quota);
    try std.testing.expectEqual(@as(u16, 500), acc.failure.?.status);
}
```

Append to `src/gateway/stream.zig`, after `test "mid-stream decoder statuses classify sensibly"`:

```zig
test "C1 R14: a decoder's quota failure is a client error with status 429; a plain one a server error" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var cfg: config.Config = .{};
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    var nc = try shared.net.Client.init(gpa, io, &env);
    defer nc.deinit();
    var creds = auth.credentials.Credentials.init(gpa, io, &env, "/nonexistent", &cfg, &nc);
    defer creds.deinit();
    var gw = Gateway.init(gpa, io, &env, &cfg, &nc, &creds);
    defer gw.deinit();
    var acc = Accumulator.init(gpa);
    defer acc.deinit();
    const quota = try Attempt.create(&gw, try providers.resolve("anthropic", "m", null), null, acc.sink());
    defer quota.destroy();
    try std.testing.expectError(error.AttemptFailed, quota.decoderFailure(.{ .kind = .http_status, .status = 429, .quota = true, .message = "m" }));
    try std.testing.expectEqual(recovery.Kind.client_error, quota.result.failure.kind);
    try std.testing.expectEqual(@as(u16, 429), quota.result.failure.status);
    const plain = try Attempt.create(&gw, try providers.resolve("anthropic", "m", null), null, acc.sink());
    defer plain.destroy();
    try std.testing.expectError(error.AttemptFailed, plain.decoderFailure(.{ .kind = .http_status, .status = 500, .message = "m" }));
    try std.testing.expectEqual(recovery.Kind.server_error, plain.result.failure.kind);
}
```

Append to `src/gateway/stream_providers_test.zig`:

```zig
test "C1 R14: a used-up quota inside a Chat Completions stream fails at once; another stream error is retried" {
    const io = std.testing.io;
    var dog = try io.concurrent(kit.watchdog, .{io});
    defer dog.cancel(io);
    const quota = kit.sseResponse("data: {\"error\":{\"message\":\"You exceeded your current quota\",\"code\":\"insufficient_quota\"}}\n\n");
    const plain = kit.sseResponse("data: {\"error\":{\"message\":\"internal\"}}\n\n");
    const ok = kit.sseResponse("data: {\"choices\":[{\"delta\":{\"content\":\"hi\"},\"finish_reason\":\"stop\"}]}\n\ndata: [DONE]\n\n");
    var srv = try kit.Server.start(&.{ .{ .bytes = quota }, .{ .bytes = plain }, .{ .bytes = ok } });
    defer srv.deinit();
    var fut = try io.concurrent(kit.Server.serve, .{ &srv, io });
    defer fut.cancel(io);
    var url_buf: [64]u8 = undefined;
    const h = try kit.Harness.init("");
    defer h.deinit();
    try h.provider("local", srv.url(&url_buf));
    try h.env.put("LOCAL_API_KEY", key);
    h.gw.retry_scale = 0.01;
    const req: event.Request = .{ .model = "m", .system = "", .messages = &.{}, .tools = &.{} };
    var cancel = std.atomic.Value(bool).init(false);
    var rec = kit.Recorder{};
    try std.testing.expectEqual(Outcome.failed, try h.gw.run(req, "local/m", rec.tee(h.acc.sink()), &cancel));
    try std.testing.expectEqual(@as(u32, 0), rec.retries);
    try std.testing.expectEqual(@as(u32, 1), srv.served.load(.acquire));
    const f = h.acc.failure.?;
    try std.testing.expectEqual(event.ErrorKind.http_status, f.kind);
    try std.testing.expectEqual(@as(u16, 429), f.status);
    try std.testing.expectEqualStrings("You exceeded your current quota", f.message);
    // Any other stream error is a server error: retried, and the next stream completes.
    var rec2 = kit.Recorder{};
    var acc2 = event.Accumulator.init(std.testing.allocator);
    defer acc2.deinit();
    try std.testing.expectEqual(Outcome.completed, try h.gw.run(req, "local/m", rec2.tee(acc2.sink()), &cancel));
    try std.testing.expectEqual(@as(u32, 1), rec2.retries);
    try std.testing.expectEqual(@as(u32, 3), srv.served.load(.acquire));
    try std.testing.expectEqualStrings("hi", (try acc2.message()).text);
}
```

Append to `src/auth/google_cloud.zig`, after `test "a failed refresh is retried on the next call, and invalidate forces a refresh"`:

```zig
test "C1 R15: invalidate drops the cached token only when it is the rejected one" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var s: Slow = .{ .io = io, .reply = "tok-a" };
    var t = Tokens.init(s.deps(), "cid", "csec");
    try std.testing.expectEqualStrings("tok-a", try t.bearer(io, a, 0));
    // A 401 for another token: the cached one stays, with no refresh.
    t.invalidate("tok-b");
    try std.testing.expectEqualStrings("tok-a", try t.bearer(io, a, 1000));
    try std.testing.expectEqual(@as(u32, 1), s.calls.load(.acquire));
    // A 401 without a token changes nothing.
    t.invalidate("");
    try std.testing.expectEqualStrings("tok-a", try t.bearer(io, a, 1000));
    try std.testing.expectEqual(@as(u32, 1), s.calls.load(.acquire));
    // A 401 for the cached token: refreshed.
    s.reply = "tok-c";
    t.invalidate("tok-a");
    try std.testing.expectEqualStrings("tok-c", try t.bearer(io, a, 1000));
    try std.testing.expectEqual(@as(u32, 2), s.calls.load(.acquire));
    // A late 401 for the token that the refresh has replaced leaves the fresh one in place.
    t.invalidate("tok-a");
    try std.testing.expectEqualStrings("tok-c", try t.bearer(io, a, 2000));
    try std.testing.expectEqual(@as(u32, 2), s.calls.load(.acquire));
}

test "C1 R15: a rejected token that is also due for a refresh costs one refresh" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = std.testing.io;
    var s: Slow = .{ .io = io, .reply = "tok-a" };
    var t = Tokens.init(s.deps(), "cid", "csec");
    try std.testing.expectEqualStrings("tok-a", try t.bearer(io, a, 0)); // expires at 3_600_000
    t.invalidate("tok-a");
    s.reply = "tok-c";
    // Inside the 300 s margin as well: one refresh for both reasons.
    try std.testing.expectEqualStrings("tok-c", try t.bearer(io, a, 3_300_000));
    try std.testing.expectEqual(@as(u32, 2), s.calls.load(.acquire));
    try std.testing.expectEqualStrings("tok-c", try t.bearer(io, a, 3_300_001));
    try std.testing.expectEqual(@as(u32, 2), s.calls.load(.acquire));
}
```

Append to `src/auth/credentials.zig`, after `test "google_cloud: bearer header from Tokens; invalidate drops only Google's cache"`:

```zig
test "C1 R15: Credentials.invalidate passes the rejected token to Google's cache" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    try env.put("CX_NO_KEYCHAIN", "1");
    var cfg: config.Config = .{};
    var client = try net.Client.init(gpa, io, &env);
    defer client.deinit();
    var creds = Credentials.init(gpa, io, &env, "/nonexistent-cx-home", &cfg, &client);
    defer creds.deinit();
    var fg: FakeGoogle = .{};
    creds.google_deps = .{ .ctx = &fg, .refreshFn = FakeGoogle.refresh, .readAdcFn = FakeGoogle.readAdc, .gcloudFn = FakeGoogle.gcloud, .storedFn = FakeGoogle.stored };
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    _ = try creds.header(a, "google-cloud", .bearer, .google_cloud, 0);
    try std.testing.expectEqual(@as(u32, 1), fg.calls);
    // A 401 for a token that is no longer cached keeps the cached one.
    creds.invalidate("google-cloud", "ya29.old");
    _ = try creds.header(a, "google-cloud", .bearer, .google_cloud, 1000);
    try std.testing.expectEqual(@as(u32, 1), fg.calls);
    creds.invalidate("google-cloud", "ya29.t");
    _ = try creds.header(a, "google-cloud", .bearer, .google_cloud, 1000);
    try std.testing.expectEqual(@as(u32, 2), fg.calls);
}
```

In the existing tests of `src/auth/google_cloud.zig`, give each `invalidate` the token it rejects:
- `test "source order: cx oauth, then ADC authorized_user, then gcloud"`: its three calls become, in order, `t.invalidate("tok-cx");`, `t.invalidate("tok-adc");` and `t.invalidate("tok-gcloud");` (each names the token the `bearer` before it returned).
- `test "a failed refresh is retried on the next call, and invalidate forces a refresh"`: the call after `s.reply = "tok-new";` becomes `t.invalidate("tok-slow");`; the call after the second `s.fail = true;` becomes `t.invalidate("tok-new");`.
- `test "gcloud output is trimmed and must look like a token"`: the call in the loop becomes `t.invalidate("ya29.abc-_.~");`.

- [ ] **Step 2: Run the tests to see them fail**

Run: `zig build test -Dtest-filter="C1 R14" --summary failures`
Expected: FAIL to compile: `no field named 'quota' in struct 'event.Failure'` (and `member function expected 0 argument(s), found 1` for `invalidate`, since the whole module is one test binary).

- [ ] **Step 3: Implement R14**

In `src/gateway/event.zig`, replace the `Failure` line with:

```zig
/// `quota`: a decoder found a used-up quota in the stream's error (C1 R14); `status` is 429.
pub const Failure = struct { kind: ErrorKind, status: u16 = 0, message: []const u8, quota: bool = false };
```

and in `Accumulator.add`, replace the `.failure` prong with:

```zig
            .failure => |f| self.failure = .{ .kind = f.kind, .status = f.status, .message = try a.dupe(u8, f.message), .quota = f.quota },
```

In `src/gateway/protocols/openai_chat.zig`, add below `const rawjson = @import("rawjson.zig");`:

```zig
const recovery = @import("../recovery.zig");
```

In `Wire`, replace the `error` field with:

```zig
    /// `code` and `type` count only as strings (C1 R14); any JSON is accepted for them.
    @"error": ?struct { message: []const u8 = "", code: ?std.json.Value = null, type: ?std.json.Value = null } = null,
```

In `Decoder.feed`, replace the line `if (w.@"error") |e| return sink.emit(...)` with:

```zig
        if (w.@"error") |e| {
            // C1 R14: a used-up quota is a client error, as an HTTP 429 with that code is.
            const quota = quotaCode(e.code) or quotaCode(e.type);
            return sink.emit(.{ .failure = .{ .kind = .http_status, .status = if (quota) 429 else 500, .quota = quota, .message = e.message } });
        }
```

Add after `fn mapFinish`:

```zig
/// C1 R14: whether `v` is a string of `recovery.quota_codes`.
fn quotaCode(v: ?std.json.Value) bool {
    const x = v orelse return false;
    if (x != .string) return false;
    for (recovery.quota_codes) |q| if (std.mem.eql(u8, x.string, q)) return true;
    return false;
}
```

In `test "fuzz: openai_chat_decode"`, replace everything from `d.finish(acc.sink()) catch return;` to the end of the test with:

```zig
            d.finish(acc.sink()) catch return;
            _ = try acc.message();
            // C1 R14: a quota failure is always a 429.
            if (acc.failure) |f| if (f.quota) try std.testing.expectEqual(@as(u16, 429), f.status);
        }
    };
    try std.testing.fuzz({}, Probe.run, .{ .corpus = &(@import("fuzz_seed").slices(.{
        "{\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"x\",\"function\":{\"name\":\"n\",\"arguments\":\"{\"}}]}}]}",
        "[DONE]",
        "{\"error\":{\"message\":\"m\",\"code\":\"insufficient_quota\"}}",
        "{\"error\":{\"message\":\"m\",\"code\":7,\"type\":[\"usage_limit_reached\"]}}",
    }) ++ @import("fuzz_corpus").openai_chat_decode.*) });
}
```

In `src/gateway/stream.zig`, replace `Attempt.decoderFailure` with:

```zig
    /// A decoder `.failure`: becomes the attempt's result instead of reaching the sink.
    fn decoderFailure(att: *Attempt, f: event.Failure) !void {
        const message = try att.redacted(f.message);
        if (f.kind != .http_status) return att.failWith(.{ .kind = .client_error, .report = f.kind, .status = f.status, .message = message });
        // C1 R14: a used-up quota sent mid-stream ends the turn, as an HTTP 429 with its code does.
        if (f.quota) return att.failWith(.{ .kind = .client_error, .status = 429, .message = message });
        const kind: recovery.Kind = if (recovery.classifyStatus(400, message) == .context_overflow) .context_overflow else recovery.classifyStatus(f.status, message);
        if (kind == .auth_expired) att.rejectToken();
        return att.failWith(.{ .kind = kind, .status = f.status, .message = message });
    }
```

- [ ] **Step 4: Implement R15**

In `src/auth/google_cloud.zig`, in `Tokens`, replace the `stale` field and its comment with:

```zig
    /// C1 R15: the Wyhash of the token a server rejected, 0 for none. Set by `invalidate`
    /// (which has no `io` to lock with); `bearer` takes it under the mutex and drops the cached
    /// token only if that is the rejected one.
    rejected: std.atomic.Value(u64) = .init(0),
```

Replace `invalidate` with:

```zig
    /// After a 401 for `token`: the next `bearer` refreshes if `token` is still the cached one.
    /// A token that a refresh has already replaced leaves the fresh one; an empty token does
    /// nothing. Lock-free.
    pub fn invalidate(self: *Tokens, token: []const u8) void {
        if (token.len == 0) return;
        self.rejected.store(tokenHash(token), .release);
    }
```

In `bearer`, replace the line `if (self.stale.swap(false, .acq_rel)) self.wipe();` with:

```zig
        const rejected = self.rejected.swap(0, .acq_rel);
        if (rejected != 0 and self.token_len > 0 and rejected == tokenHash(self.token_buf[0..self.token_len])) self.wipe();
```

Add after `pub const Tokens = struct { ... };` (before `fn stop`):

```zig
/// C1 R15: what `Tokens.rejected` holds for `token`; never 0, which means none.
fn tokenHash(token: []const u8) u64 {
    const h = std.hash.Wyhash.hash(0, token);
    return if (h == 0) 1 else h;
}
```

After the file's doc comment line `//! through `Deps`, so tests never touch a real endpoint, file, or binary.`, add:

```zig
//! A 401 drops the cached token only when it is the one the server rejected (C1 R15).
```

In `src/auth/credentials.zig`, in `Credentials.invalidate`, replace the last line with:

```zig
        if (self.google_ids_overflow or self.isGoogleId(provider_id)) g.tokens.invalidate(token);
```

and its doc comment with:

```zig
    /// Forces fresh credentials for `provider_id` after the server rejected `token`, the
    /// bearer token it was sent (empty when there was none). API keys and Copilot tokens are
    /// never cached, so only Google and ChatGPT tokens are dropped, and each only if it is the
    /// rejected one (C1 R15).
```

In `src/gateway/stream.zig`, replace the doc comment of `Attempt.rejectToken` with:

```zig
    /// Rules out the token a 401 was for, also when no retry follows: the next request must
    /// not use it either. Google's and ChatGPT's caches drop it only while it is the cached one.
```

- [ ] **Step 5: Check the sizes**

Run: `wc -l src/gateway/stream.zig src/gateway/protocols/openai_chat.zig src/gateway/stream_providers_test.zig src/auth/google_cloud.zig src/auth/credentials.zig`
Expected: about 1,312, 525, 432, 700 and 690; none over 1,500.

- [ ] **Step 6: Run the narrow tests**

Run: `zig build test -Dtest-filter="C1 R14" --summary failures`
Expected: PASS (3 tests).
Run: `zig build test -Dtest-filter="C1 R15" --summary failures`
Expected: PASS (3 tests).
Run: `zig build test -Dtest-filter="openai chat" --summary failures && zig build test -Dtest-filter="invalidate" --summary failures && zig build test -Dtest-filter="source order" --summary failures && zig build test -Dtest-filter="gcloud output" --summary failures`
Expected: PASS (the older tests hold with the new `invalidate`).

- [ ] **Step 7: Run `task ci` and commit**

Run: `task ci`
Expected: exit 0.

```bash
git add src/gateway/event.zig src/gateway/protocols/openai_chat.zig src/gateway/stream.zig src/gateway/stream_providers_test.zig src/auth/google_cloud.zig src/auth/credentials.zig
git commit -m "fix(gateway,auth): a used-up quota inside a Chat Completions stream is not retried; Google's invalidate drops only the rejected token (C1 R14, R15)

Claude-Session: https://claude.ai/code/session_013kg9L3isTJdk8x68gw6yuv"
```

---

### Task 10: Absolute patterns match their real folder, and lock files never block

**Implements:** R16, R17

**Files:**
- Create: `src/permissions/resolve.zig` — `resolveRules`, `realForm`, private `literalEnd`; its tests
- Modify: `src/permissions/types.zig` — `Rule` (new field `real_pattern`)
- Modify: `src/permissions/permissions.zig` — export `resolveRules`; the test block imports `resolve.zig`
- Modify: `src/permissions/patterns.zig` — `ofPath`, `ofRead` (its tail check moves into a new private `tailMayMatch`, tried for both forms), new private `either`; one test
- Modify: `src/permissions/decide.zig` — one test
- Modify: `src/permissions/permissions_fuzz.zig` — `onePattern` sets `real_pattern`
- Modify: `src/runtime/runtime.zig` — `Runtime.initWith` (user and project rules through `resolveRules` before `permissions.State.init`); one test
- Modify: `src/subagent/discover.zig` — `find` (each agent's rules through `resolveRules`), new import of `permissions`; one test
- Modify: `docs/permissions.md` — the `/tmp` bullet
- Modify: `src/shared/regular_file.zig` — new `openLock`; one test
- Modify: `src/permissions/store.zig` — `Store.change` opens `permissions.lock` with `openLock`; one test
- Modify: `src/auth/store.zig` — `Store.lock` opens `auth.lock` with `openLock`, then `File.lock`; one test
- Modify: `src/auth/credentials.zig` — `storeErrorMessage` names `auth.lock`; one test
- Modify: `src/hooks/trust.zig` — `store` opens `trusted.lock` with `openLock`; new `storeErrorText`; one test
- Modify: `src/ui/run.zig` — the `trust.store` error note in the trust answer (`Ui` method that calls `hooks_mod.trust.store`) uses `trust.storeErrorText`

**Interfaces:**
- Consumes:
  - `std.Io.Dir.realPathFileAbsoluteAlloc(io: Io, absolute_path: []const u8, allocator: Allocator) RealPathFileAllocError![:0]u8`
  - `patterns.rule(r_: types.Rule, t: Target, at: Places) Match`; `fn onePath(pattern, path, at: Places, p: Target.Path, allow: bool) Match` (private); `Match = enum { no, maybe, yes }`
  - `decide.decide(p: Policy, targets: []const Target) Verdict`; `Policy.agent_rules: []const AgentRules`; `AgentRules = struct { agent: []const u8, rules: []const types.Rule }`; `Verdict.why` tag `.agent_rule`
  - `permissions.State.init(gpa, io, o: Options) State` with `Options.user_rules`, `Options.project_rules: []const types.Rule`
  - `subagent.discover.find(gpa, io, home, root, user: config.agent_rules.UserAgents, cfg: *const config.Config) error{ OutOfMemory, Canceled }!Set`; `Set.get(name) ?*const Agent`; `defs.Agent.rules: []const permissions.Rule`; test `Fixture{ tmp, arena, base, home, root }.write(rel, data)`, `.find_(user, cfg)`
  - `std.posix.openat(dir_fd, file_path, flags: O, mode: mode_t) OpenError!fd_t`; `std.Io.File.Permissions.toMode()`; `File.stat(io)`, `File.lock(io, .exclusive)`, `File.tryLock(io, .exclusive)`
  - `shared.regular_file.makePipe(path) !void` (tests)
  - `permissions/store.zig`: `errorText(e: anyerror) []const u8`, test `TestHome{ tmp, arena, home }.store(root) Store`, `Store.change(arena, c: Change) ![]Approval`
  - `auth/store.zig`: `Store.init(gpa, io, env, home) Store`, `Store.put(provider, cred) !void`, test `testEnv(gpa)`
  - `hooks/trust.zig`: `store(a, io, home, root, print: *const [64]u8, yes: bool, now_ms: i64) !void`, `pub const lock_name = "trusted.lock"`, test `TestHome.put(root, print, yes, at)`, `print_a`
- Produces:
  - `types.Rule.real_pattern: ?[]const u8 = null`
  - `permissions.resolveRules(arena: std.mem.Allocator, io: std.Io, rules: []const types.Rule) error{ OutOfMemory, Canceled }![]types.Rule`
  - `permissions.resolve.realForm(arena, io, pattern: []const u8) error{ OutOfMemory, Canceled }!?[]const u8` (file-level `pub`, used by tests)
  - `shared.regular_file.openLock(io: std.Io, path: []const u8, permissions: std.Io.File.Permissions) !std.Io.File` — `error.NotRegularFile` for anything but a regular file, a symlink included
  - `hooks.trust.storeErrorText(e: anyerror) ?[]const u8`

- [ ] **Step 1: Write the failing tests for R16**

The tests of the new `src/permissions/resolve.zig` come with its code in Step 3; here are the tests in existing files.

Append to `src/permissions/patterns.zig`:

```zig
test "C1 R16: a rule's second form matches the real spelling of its folder" {
    const at: Places = .{ .root = "/p", .real_root = "/p", .home = "/h" };
    const edit = struct {
        fn of(given: []const u8, real: []const u8) Target {
            return .{ .text = given, .subject = .{ .edit = .{ .given = given, .real = real, .inside = false } } };
        }
    }.of;
    const expectEqual = std.testing.expectEqual;
    for ([_]types.Decision{ .deny, .ask }) |action| {
        const r: types.Rule = .{ .tool = .edit, .pattern = "/l/x", .real_pattern = "/r/x", .action = action };
        try expectEqual(Match.yes, rule(r, edit("/r/x", "/r/x"), at));
        try expectEqual(Match.yes, rule(r, edit("/l/x", "/r/x"), at));
        try expectEqual(Match.no, rule(r, edit("/r/y", "/r/y"), at));
        // One form only: the real spelling is not covered.
        try expectEqual(Match.no, rule(.{ .tool = .edit, .pattern = "/l/x", .action = action }, edit("/r/x", "/r/x"), at));
    }
    const allow: types.Rule = .{ .tool = .edit, .pattern = "/l/*", .real_pattern = "/r/*", .action = .allow };
    try expectEqual(Match.yes, rule(allow, edit("/r/y", "/r/y"), at));
    try expectEqual(Match.yes, rule(allow, edit("/l/y", "/r/y"), at));
    // The given and the real path must each fit one of the forms.
    try expectEqual(Match.no, rule(allow, edit("/l/y", "/q/y"), at));
    try expectEqual(Match.no, rule(allow, edit("/q/y", "/r/y"), at));
    try expectEqual(Match.no, rule(.{ .tool = .edit, .pattern = "/l/*", .action = .allow }, edit("/l/y", "/r/y"), at));
    // A command's read with a glob tail (`cat /r/*`) meets the second form too.
    const read: Target.Read = .{ .path = .{ .given = "/r", .real = "/r", .inside = false }, .tail = "*" };
    try expectEqual(Match.maybe, ofRead(.{ .tool = .read, .pattern = "/l/x", .real_pattern = "/r/x", .action = .deny }, read, at));
    try expectEqual(Match.no, ofRead(.{ .tool = .read, .pattern = "/l/x", .action = .deny }, read, at));
}
```

Append to `src/permissions/decide.zig`:

```zig
test "C1 R16: an agent's deny rule on a symlinked folder denies an edit of the real file" {
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "real");
    try tmp.dir.writeFile(io, .{ .sub_path = "real/x", .data = "" });
    try tmp.dir.symLink(io, "real", "link", .{});
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    const rules = [_]types.Rule{.{ .tool = .edit, .pattern = try std.fs.path.join(a, &.{ base, "link", "x" }), .action = .deny }};
    const resolved = try @import("resolve.zig").resolveRules(a, io, &rules);
    const real_x = try std.fs.path.join(a, &.{ base, "real", "x" });
    const t: Target = .{ .text = real_x, .subject = .{ .edit = .{ .given = real_x, .real = real_x, .inside = true } } };
    const agents = [_]AgentRules{.{ .agent = "rev", .rules = resolved }};
    const v = decide(.{ .mode = .full_access, .agent_rules = &agents, .places = .{ .root = base, .real_root = base, .home = null } }, &.{t});
    try std.testing.expectEqual(Decision.deny, v.decision);
    try std.testing.expect(v.why == .agent_rule);
    // Unresolved, the rule does not see the real spelling.
    const plain = [_]AgentRules{.{ .agent = "rev", .rules = &rules }};
    try std.testing.expectEqual(Decision.allow, decide(.{ .mode = .full_access, .agent_rules = &plain, .places = .{ .root = base, .real_root = base, .home = null } }, &.{t}).decision);
}
```

Append to `src/subagent/discover.zig`:

```zig
test "C1 R16: an agent's absolute rule pattern gets the real spelling of its folder" {
    var f = try Fixture.init();
    defer f.deinit();
    const a = f.arena.allocator();
    try f.write("real/x", "");
    try f.tmp.dir.symLink(test_io, "real", "link", .{});
    const link_x = try std.fs.path.join(a, &.{ f.base, "link", "x" });
    const real_x = try std.fs.path.join(a, &.{ f.base, "real", "x" });
    try f.write("repo/.cx/agents/rev.md", try std.fmt.allocPrint(a, "---\ndescription: Reviews\npermissions: [{{\"tool\":\"edit\",\"pattern\":\"{s}\",\"action\":\"deny\"}}]\n---\n", .{link_x}));
    const cfg: config.Config = .{};
    var set = try f.find_(.{}, &cfg);
    defer set.deinit();
    const rules = set.get("rev").?.rules;
    try std.testing.expectEqual(@as(usize, 1), rules.len);
    try std.testing.expectEqualStrings(link_x, rules[0].pattern.?);
    try std.testing.expectEqualStrings(real_x, rules[0].real_pattern.?);
}
```

Append at the end of `src/runtime/runtime.zig` (after its last test; the file has no `refAllDecls` block):

```zig
test "C1 R16: the user's and the project's absolute rule patterns get the real spelling of their folder" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "repo/.git", "home", "real" }) |d| try tmp.dir.createDirPath(io, d);
    try tmp.dir.writeFile(io, .{ .sub_path = "real/x", .data = "" });
    try tmp.dir.symLink(io, "real", "link", .{});
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    const root = try std.fs.path.join(a, &.{ base, "repo" });
    const home = try std.fs.path.join(a, &.{ base, "home" });
    const link_x = try std.fs.path.join(a, &.{ base, "link", "x" });
    const real_x = try std.fs.path.join(a, &.{ base, "real", "x" });
    try tmp.dir.writeFile(io, .{ .sub_path = "home/config.jsonc", .data = try std.fmt.allocPrint(a, "{{\"permissions\":[{{\"tool\":\"read\",\"pattern\":\"{s}\",\"action\":\"deny\"}}]}}", .{link_x}) });
    try tmp.dir.writeFile(io, .{ .sub_path = "repo/cx.jsonc", .data = try std.fmt.allocPrint(a, "{{\"permissions\":[{{\"tool\":\"edit\",\"pattern\":\"{s}\",\"action\":\"ask\"}}]}}", .{link_x}) });
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    try env.put("CX_HOME", home);
    try env.put("CX_NO_KEYCHAIN", "1");
    var warn: std.Io.Writer.Allocating = .init(a);
    const rt = try Runtime.initWith(gpa, io, &env, root, &warn.writer);
    defer rt.deinit();
    try std.testing.expectEqual(@as(usize, 1), rt.permissions.user_rules.len);
    try std.testing.expectEqualStrings(link_x, rt.permissions.user_rules[0].pattern.?);
    try std.testing.expectEqualStrings(real_x, rt.permissions.user_rules[0].real_pattern.?);
    try std.testing.expectEqualStrings(real_x, rt.permissions.project_rules[0].real_pattern.?);
}
```

In `src/permissions/permissions_fuzz.zig`, in `onePattern`, add after the loop `for ([_]types.Tool{ .read, .edit, .web, .shell, .mcp }, targets) |tool, t| { ... }`:

```zig
    // C1 R16: a second form only widens what a deny or an ask matches, and an allow by both
    // forms is still refused by a deny of the same forms.
    if (pattern.len > 0 and pattern[0] == '/') {
        const real = try std.mem.concat(a, u8, &.{ "/q", pattern });
        for ([_]types.Tool{ .read, .edit }, targets[0..2]) |tool, t| {
            if (!patterns.valid(tool, pattern)) continue;
            const one = patterns.rule(.{ .tool = tool, .pattern = pattern, .action = .deny }, t, at);
            const two = patterns.rule(.{ .tool = tool, .pattern = pattern, .real_pattern = real, .action = .deny }, t, at);
            if (one == .yes) try testing.expect(two == .yes);
            const allow = patterns.rule(.{ .tool = tool, .pattern = pattern, .real_pattern = real, .action = .allow }, t, at);
            if (allow == .yes) try testing.expect(two != .no);
        }
    }
```

- [ ] **Step 2: Run the R16 tests to see them fail**

Run: `zig build test -Dtest-filter="C1 R16" --summary failures`
Expected: FAIL to compile: `no field named 'real_pattern' in struct 'types.Rule'` (and `unable to load 'resolve.zig'`).

- [ ] **Step 3: Implement R16**

In `src/permissions/types.zig`, in `Rule`, add after `source`:

```zig
    /// C1 R16: `pattern` with the real spelling of its folder, when that differs. Set by
    /// `permissions.resolveRules`. A deny or ask matches by either form; an allow needs one
    /// form for the given path and one for the real path.
    real_pattern: ?[]const u8 = null,
```

Create `src/permissions/resolve.zig`:

```zig
//! C1 R16: the second form of an absolute rule pattern, with its folder spelled as it really
//! is. On macOS a deny of `/tmp/x` then also covers `/private/tmp/x`.
const std = @import("std");
const types = @import("types.zig");

/// Copies of `rules` in `arena`. A path rule whose pattern is absolute and whose literal
/// prefix resolves to another real path gets `real_pattern = <real prefix><rest>`. At most one
/// `realpath` per absolute pattern. Reads the file system: never before the first paint.
pub fn resolveRules(arena: std.mem.Allocator, io: std.Io, rules: []const types.Rule) error{ OutOfMemory, Canceled }![]types.Rule {
    const out = try arena.dupe(types.Rule, rules);
    for (out) |*r| {
        if (r.tool != .read and r.tool != .edit and r.tool != .any) continue;
        const pattern = r.pattern orelse continue;
        r.real_pattern = try realForm(arena, io, pattern);
    }
    return out;
}

/// `pattern` with its literal prefix resolved. Null when the pattern is not absolute, has a
/// glob in its first part, or its prefix does not resolve or resolves to itself.
pub fn realForm(arena: std.mem.Allocator, io: std.Io, pattern: []const u8) error{ OutOfMemory, Canceled }!?[]const u8 {
    if (pattern.len < 2 or pattern[0] != '/') return null;
    const end = literalEnd(pattern) orelse return null;
    const prefix = pattern[0..end];
    const real = std.Io.Dir.realPathFileAbsoluteAlloc(io, prefix, arena) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Canceled => return error.Canceled,
        else => return null,
    };
    if (std.mem.eql(u8, real, prefix)) return null;
    return try std.mem.concat(arena, u8, &.{ real, pattern[end..] });
}

/// Where the parts before the first one with `*`, `?`, `[` or `\` end: `/a/b` of `/a/b/*.zig`.
/// A slash at the end stays in the rest. Null for a glob in the first part.
fn literalEnd(pattern: []const u8) ?usize {
    const body = if (pattern[pattern.len - 1] == '/') pattern.len - 1 else pattern.len;
    var end: usize = 0;
    var start: usize = 1;
    while (start <= body) {
        const next = std.mem.indexOfScalarPos(u8, pattern[0..body], start, '/') orelse body;
        if (std.mem.indexOfAny(u8, pattern[start..next], "*?[\\") != null) break;
        end = next;
        start = next + 1;
    }
    return if (end == 0) null else end;
}

test "C1 R16: the literal prefix of an absolute pattern is resolved; the rest is kept" {
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "real/sub");
    try tmp.dir.writeFile(io, .{ .sub_path = "real/x", .data = "" });
    try tmp.dir.symLink(io, "real", "link", .{});
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    const link = try std.fs.path.join(a, &.{ base, "link" });
    const real = try std.fs.path.join(a, &.{ base, "real" });
    const C = struct { []const u8, ?[]const u8 };
    for ([_]C{
        .{ try std.mem.concat(a, u8, &.{ link, "/x" }), try std.mem.concat(a, u8, &.{ real, "/x" }) },
        .{ try std.mem.concat(a, u8, &.{ link, "/*.zig" }), try std.mem.concat(a, u8, &.{ real, "/*.zig" }) },
        .{ try std.mem.concat(a, u8, &.{ link, "/sub/" }), try std.mem.concat(a, u8, &.{ real, "/sub/" }) },
        .{ try std.mem.concat(a, u8, &.{ link, "/sub/**" }), try std.mem.concat(a, u8, &.{ real, "/sub/**" }) },
        .{ try std.mem.concat(a, u8, &.{ link, "/s[u]b/x" }), try std.mem.concat(a, u8, &.{ real, "/s[u]b/x" }) },
        // Already real.
        .{ try std.mem.concat(a, u8, &.{ real, "/x" }), null },
        // The prefix does not exist.
        .{ try std.mem.concat(a, u8, &.{ link, "/none" }), null },
        .{ try std.mem.concat(a, u8, &.{ link, "/none/*" }), null },
        // A glob in the first part, or not absolute.
        .{ "/*/x", null },
        .{ "/[ab]/x", null },
        .{ "/", null },
        .{ "src/*.zig", null },
        .{ "~/x", null },
    }) |c| {
        errdefer std.debug.print("{s}\n", .{c[0]});
        const got = try realForm(a, io, c[0]);
        if (c[1]) |want| try std.testing.expectEqualStrings(want, got.?) else try std.testing.expectEqual(null, got);
    }
}

test "C1 R16: resolveRules copies the rules and sets the second form of path rules only" {
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "real");
    try tmp.dir.writeFile(io, .{ .sub_path = "real/x", .data = "" });
    try tmp.dir.symLink(io, "real", "link", .{});
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    const link_x = try std.fs.path.join(a, &.{ base, "link", "x" });
    const rules = [_]types.Rule{
        .{ .tool = .read, .pattern = link_x, .action = .deny },
        .{ .tool = .any, .pattern = link_x, .action = .ask },
        .{ .tool = .shell, .pattern = try std.mem.concat(a, u8, &.{ link_x, " *" }), .action = .deny },
        .{ .tool = .edit, .action = .deny },
    };
    const out = try resolveRules(a, io, &rules);
    try std.testing.expectEqual(@as(usize, 4), out.len);
    const real_x = try std.fs.path.join(a, &.{ base, "real", "x" });
    try std.testing.expectEqualStrings(real_x, out[0].real_pattern.?);
    try std.testing.expectEqualStrings(real_x, out[1].real_pattern.?);
    try std.testing.expectEqual(null, out[2].real_pattern);
    try std.testing.expectEqual(null, out[3].real_pattern);
    try std.testing.expectEqual(null, rules[0].real_pattern);
    try std.testing.expectEqualStrings(link_x, out[0].pattern.?);
}
```

In `src/permissions/permissions.zig`, add after `pub const suggest = @import("suggest.zig");`:

```zig
pub const resolve = @import("resolve.zig");
pub const resolveRules = resolve.resolveRules;
```

and in its `test` block add `_ = @import("resolve.zig");`.

In `src/permissions/patterns.zig`, replace `ofPath` with:

```zig
fn ofPath(r: types.Rule, p: Target.Path, at: Places) Match {
    const allow = r.action == .allow;
    if (allow and p.guarded and (r.pattern == null or hasGlob(r.pattern.?))) return .no;
    const pattern = r.pattern orelse return .yes;
    // C1 R16: either form of the pattern, for the given and for the real path.
    const a = either(onePath(pattern, p.given, at, p, allow), if (r.real_pattern) |s| onePath(s, p.given, at, p, allow) else .no);
    const b = either(onePath(pattern, p.real, at, p, allow), if (r.real_pattern) |s| onePath(s, p.real, at, p, allow) else .no);
    if (allow) return yes(a == .yes and b == .yes);
    if (a == .yes or b == .yes) return .yes;
    if (a == .maybe or b == .maybe) return .maybe;
    // The real path may be in the folder that the pattern is about.
    const unknown = if (pattern[0] == '/') false else if (std.mem.startsWith(u8, pattern, "~/")) at.home_unknown else at.root_unknown;
    return if (unknown) .maybe else .no;
}

/// The stronger answer: yes over maybe over no.
fn either(x: Match, y: Match) Match {
    if (x == .yes or y == .yes) return .yes;
    if (x == .maybe or y == .maybe) return .maybe;
    return .no;
}
```

In the same file, replace `ofRead` with the version below, so a command's read with a glob tail (`cat /tmp/x/*`) is also checked against the second form; the tail check moves into `tailMayMatch`, unchanged:

```zig
fn ofRead(r: types.Rule, x: Target.Read, at: Places) Match {
    const pattern = r.pattern orelse return .yes;
    const m = ofPath(r, x.path, at);
    if (m != .no) return m;
    const tail = x.tail orelse return .no;
    if (tailMayMatch(pattern, x, tail, at)) return .maybe;
    // C1 R16: the real spelling of an absolute pattern, too.
    if (r.real_pattern) |real| if (tailMayMatch(real, x, tail, at)) return .maybe;
    return .no;
}

/// Whether a path below `x`'s folder that fits `tail` may match `pattern`.
fn tailMayMatch(pattern: []const u8, x: Target.Read, tail: []const u8, at: Places) bool {
    const home = std.mem.startsWith(u8, pattern, "~/");
    const whole = pattern[0] == '/';
    const body = std.mem.trim(u8, if (home) pattern[2..] else pattern, "/");
    const bases = [_]?[]const u8{ if (whole) "/" else if (home) at.home else at.root, if (whole) null else if (home) at.real_home else at.real_root };
    const folders = [_][]const u8{ x.path.given, x.path.real };
    for (bases, 0..) |b, i| for (folders, 0..) |folder, k| {
        const base = b orelse continue;
        if (i == 1 and bases[0] != null and std.mem.eql(u8, base, bases[0].?)) continue;
        if (k == 1 and std.mem.eql(u8, folder, folders[0])) continue;
        if (globs.mayMatch(.{ .folder = folder, .tail = tail, .lists = x.lists }, .{
            .base = base,
            .body = body,
            .anchored = whole or home or std.mem.indexOfScalar(u8, body, '/') != null,
            .only_folders = pattern[pattern.len - 1] == '/',
        })) return true;
    };
    return false;
}
```

In `src/runtime/runtime.zig`, in `Runtime.initWith`, replace the `var state: permissions.State = .init(gpa, io, .{ ... });` statement with:

```zig
        // C1 R16: copies in the permissions arena, with the real spelling of absolute patterns.
        const user_rules = try permissions.resolveRules(parena.allocator(), io, loaded.user_rules);
        const project_rules = try permissions.resolveRules(parena.allocator(), io, loaded.project_rules);
        var state: permissions.State = .init(gpa, io, .{
            // `config.load` has checked it.
            .mode = if (loaded.value.permission_mode) |m| permissions.Mode.parse(m) orelse .ask else .ask,
            .user_rules = user_rules,
            .project_rules = project_rules,
            .places = try tools.targets.places(parena.allocator(), io, env, root),
            .home = home,
        });
```

In `src/subagent/discover.zig`, add after `const gateway = @import("../gateway/gateway.zig");`:

```zig
const permissions = @import("../permissions/permissions.zig");
```

and in `find`, replace `try f.checkModels();` with:

```zig
    try f.checkModels();
    // C1 R16: an agent's absolute patterns also match the real spelling of their folder.
    for (f.agents.items) |*x| x.rules = try permissions.resolveRules(a, io, x.rules);
```

In `docs/permissions.md`, replace the bullet that starts `- On macOS \`/tmp\` is \`/private/tmp\`` with:

```markdown
- On macOS `/tmp` is `/private/tmp`, and the same holds for any symlink. A rule whose pattern starts with `/` also matches the real spelling of its folder: when cx starts, it resolves the part of the pattern before the first glob character. So `{ "tool": "read", "pattern": "/tmp/data/**", "action": "deny" }` stops `/private/tmp/data/x` too, and an "allow" of `/tmp/data/**` allows a file whose given and real paths each fit one of the two spellings. A pattern whose folder does not exist when cx starts, or that has a glob in its first part (`/*/data`), has only the spelling it was written with.
```

- [ ] **Step 4: Run the R16 tests**

Run: `wc -l src/permissions/patterns.zig src/permissions/decide.zig src/permissions/resolve.zig src/runtime/runtime.zig src/subagent/discover.zig`
Expected: about 595, 390, 150, 925 and 535; none over 1,500.
Run: `zig build test -Dtest-filter="C1 R16" --summary failures`
Expected: PASS (6 tests).
Run: `zig build test -Dtest-filter="R21: paths" --summary failures && zig build test -Dtest-filter="fuzz: permission_patterns" --summary failures`
Expected: PASS.

- [ ] **Step 5: Write the failing tests for R17**

Append to `src/shared/regular_file.zig`:

```zig
test "C1 R17: openLock creates a missing lock 0600 and keeps what it holds; a pipe or a symlink is refused at once" {
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    const lock = try std.fs.path.join(a, &.{ base, "x.lock" });
    const perm: File.Permissions = .fromMode(0o600);
    {
        const f = try openLock(io, lock, perm);
        defer f.close(io);
        try std.testing.expectEqual(@as(std.posix.mode_t, 0o600), (try f.stat(io)).permissions.toMode() & 0o777);
        // flock works on the read-only descriptor.
        try std.testing.expect(try f.tryLock(io, .exclusive));
    }
    try tmp.dir.writeFile(io, .{ .sub_path = "x.lock", .data = "kept" });
    (try openLock(io, lock, perm)).close(io);
    try std.testing.expectEqualStrings("kept", try tmp.dir.readFileAlloc(io, "x.lock", a, .limited(10)));
    const pipe = try std.fs.path.join(a, &.{ base, "pipe" });
    try makePipe(pipe);
    const began = std.Io.Timestamp.now(io, .awake).toMilliseconds();
    try std.testing.expectError(error.NotRegularFile, openLock(io, pipe, perm));
    try std.testing.expect(std.Io.Timestamp.now(io, .awake).toMilliseconds() - began < 100);
    try tmp.dir.symLink(io, "x.lock", "to_lock", .{});
    try std.testing.expectError(error.NotRegularFile, openLock(io, try std.fs.path.join(a, &.{ base, "to_lock" }), perm));
}
```

Append to `src/permissions/store.zig`:

```zig
test "C1 R17: a pipe in the place of permissions.lock is an error, not a hang" {
    var t = try TestHome.init();
    defer t.deinit();
    const a = t.arena.allocator();
    try shared.regular_file.makePipe(try std.fs.path.join(a, &.{ t.home, lock_name }));
    try std.testing.expectError(error.NotRegularFile, t.store("/one").change(a, .{ .add = .{ .site = "a" } }));
    try std.testing.expectEqualStrings("permissions.json or permissions.lock is not a regular file", errorText(error.NotRegularFile));
}
```

Append to `src/auth/store.zig`, after `test "waiting for the lock can be cancelled"`:

```zig
test "C1 R17: a pipe in the place of auth.lock is an error, not a hang" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(home);
    const lock_path = try std.fs.path.join(gpa, &.{ home, lock_name });
    defer gpa.free(lock_path);
    try shared.regular_file.makePipe(lock_path);
    var env = try testEnv(gpa);
    defer env.deinit();
    var st = Store.init(gpa, io, &env, home);
    try std.testing.expectError(error.NotRegularFile, st.put("p", .{ .api_key = "k" }));
}
```

Append to `src/auth/credentials.zig`:

```zig
test "C1 R17: a lock that is not a regular file is named" {
    try std.testing.expectEqualStrings("~/.cx/auth.lock is not a regular file; remove it", storeErrorMessage(error.NotRegularFile).?);
}
```

Append to `src/hooks/trust.zig`, after `test "R6: a lock that another cx holds is waited for, but not for long"`:

```zig
test "C1 R17: a pipe in the place of trusted.lock is an error, not a hang, and its text names it" {
    var t = try TestHome.init();
    defer t.deinit();
    try shared.regular_file.makePipe(try std.fs.path.join(t.arena.allocator(), &.{ t.home, lock_name }));
    try std.testing.expectError(error.NotRegularFile, t.put("/one", &print_a, true, 1));
    try std.testing.expectEqualStrings("trusted.lock is not a regular file", storeErrorText(error.NotRegularFile).?);
    try std.testing.expectEqual(null, storeErrorText(error.StoreBusy));
}
```

- [ ] **Step 6: Run the R17 tests to see them fail**

Run: `zig build test -Dtest-filter="C1 R17" --summary failures`
Expected: FAIL to compile: `use of undeclared identifier 'openLock'` (and `'storeErrorText'`). (Before the fix the store tests would block for good in `createFile` on the pipe; the compile error stops the run before that.)

- [ ] **Step 7: Implement R17**

In `src/shared/regular_file.zig`, add after `fn check`:

```zig
/// C1 R17: a lock file in a folder of cx's state: created 0600 (`permissions`) if missing,
/// never truncated, never followed through a symlink, opened without waiting (a named pipe
/// opens at once read-only with `O_NONBLOCK`) and only kept when it is a regular file; anything
/// else, a symlink included, is closed and gives `error.NotRegularFile`. `flock` works on the
/// read-only descriptor. `path` is absolute.
pub fn openLock(io: std.Io, path: []const u8, permissions: File.Permissions) !File {
    const fd = std.posix.openat(std.posix.AT.FDCWD, path, .{
        .ACCMODE = .RDONLY,
        .CREAT = true,
        .CLOEXEC = true,
        .NOCTTY = true,
        .NONBLOCK = true,
        .NOFOLLOW = true,
    }, permissions.toMode()) catch |e| return switch (e) {
        // `O_NOFOLLOW`: the lock is a symlink.
        error.SymLinkLoop => error.NotRegularFile,
        else => e,
    };
    const file: File = .{ .handle = fd, .flags = .{ .nonblocking = false } };
    errdefer file.close(io);
    if ((try file.stat(io)).kind != .file) return error.NotRegularFile;
    return file;
}
```

and replace the file's first two doc lines (`//! Opens files whose name others can choose: …` and `//! instruction files. Only regular ones: opening or reading a named`) with:

```zig
//! Opens files whose name others can choose: what tools and previews read, config files,
//! instruction files and cx's lock files (C1 R17). Only regular ones: opening or reading a named
```

(keeping the third line, `//! pipe or a device can block for good, and no cancel ends that everywhere.`, as it is).

In `src/permissions/store.zig`, in `Store.change`, replace the `const lock = try cwd.createFile(...)` line with:

```zig
        // C1 R17: a pipe or a device in its place must not block.
        const lock = try shared.regular_file.openLock(s.io, try std.fs.path.join(arena, &.{ s.home, lock_name }), file_perm);
```

In `src/auth/store.zig`, replace the last line of `Store.lock` (`return .{ .io = self.io, .file = try cwd.createFile(...) };`) with:

```zig
        // C1 R17: a pipe or a device in its place must not block; the wait for the lock can
        // still be cancelled.
        const file = try shared.regular_file.openLock(self.io, path, file_perm);
        errdefer file.close(self.io);
        try file.lock(self.io, .exclusive);
        return .{ .io = self.io, .file = file };
```

In `src/auth/credentials.zig`, in `storeErrorMessage`, add before `else => null,`:

```zig
        error.NotRegularFile => "~/.cx/auth.lock is not a regular file; remove it",
```

In `src/hooks/trust.zig`, in `store`, replace the `const lock = try cwd.createFile(...)` line with:

```zig
    // C1 R17: a pipe or a device in its place must not block.
    const lock = try shared.regular_file.openLock(io, try std.fs.path.join(a, &.{ home, lock_name }), file_perm);
```

and add after `store`:

```zig
/// C1 R17: the text for an error of `store` that is about a file of cx's state; null for the
/// rest, which are shown by name.
pub fn storeErrorText(e: anyerror) ?[]const u8 {
    return switch (e) {
        error.NotRegularFile => lock_name ++ " is not a regular file",
        else => null,
    };
}
```

In `src/ui/run.zig`, in the method that calls `hooks_mod.trust.store(arena.allocator(), ui.o.io, rt.home, ...)`, replace its `catch |e| { ... }` block with:

```zig
        hooks_mod.trust.store(arena.allocator(), ui.o.io, rt.home, rt.permissions.places.real_root, &rt.hooks.print, yes, now_ms) catch |e| {
            if (e == error.Canceled) return e;
            // C1 R17: name the file when it is the problem.
            if (hooks_mod.trust.storeErrorText(e)) |text| return ui.app.noteFmt("{s} until cx ends, but the answer could not be stored: {s}", .{ what, text }, .{ .fg = .red });
            return ui.app.noteFmt("{s} until cx ends, but the answer could not be stored: {t}", .{ what, e }, .{ .fg = .red });
        };
```

- [ ] **Step 8: Run the R17 tests**

Run: `wc -l src/shared/regular_file.zig src/permissions/store.zig src/auth/store.zig src/auth/credentials.zig src/hooks/trust.zig src/ui/run.zig`
Expected: about 190, 550, 620, 695, 380 and the size `run.zig` had before plus 2; none over 1,500.
Run: `zig build test -Dtest-filter="C1 R17" --summary failures`
Expected: PASS (5 tests), each within a second.
Run: `zig build test -Dtest-filter="R18: a lock that another cx holds" --summary failures && zig build test -Dtest-filter="R6: a lock that another cx holds" --summary failures && zig build test -Dtest-filter="waiting for the lock can be cancelled" --summary failures && zig build test -Dtest-filter="every error of the store" --summary failures`
Expected: PASS (a lock held by another descriptor is still waited for, and the wait can be cancelled).

- [ ] **Step 9: Run `task ci` and commit**

Run: `task ci`
Expected: exit 0.

```bash
git add src/permissions/resolve.zig src/permissions/types.zig src/permissions/permissions.zig src/permissions/patterns.zig src/permissions/decide.zig src/permissions/permissions_fuzz.zig src/runtime/runtime.zig src/subagent/discover.zig docs/permissions.md src/shared/regular_file.zig src/permissions/store.zig src/auth/store.zig src/auth/credentials.zig src/hooks/trust.zig src/ui/run.zig
git commit -m "fix(permissions,auth,hooks): absolute patterns also match their real folder; lock files open without blocking (C1 R16, R17)

Claude-Session: https://claude.ai/code/session_013kg9L3isTJdk8x68gw6yuv"
```

---

### Task 11: Cancelled compaction charges, the skill load re-check, and a Stop block after a cancel

**Implements:** R18, R19, R20

**Files:**
- Modify: `src/compactor/run.zig`: `Outcome` (`cancelled` carries `[]const Charge`), `compact` (both `return .cancelled` sites), the doc comment of `compact`
- Modify: `src/agent/compact.zig`: `run`, the `.cancelled` prong of its `switch (out)`
- Modify: `src/agent/compactor_run_test.zig`: the three `expectEqual(run.Outcome.cancelled, …)` lines in "R14: a cancel leaves the history and the log as they were" and "R14: a cancel after a failed attempt logs that attempt's charge, and nothing else changes"
- Modify: `src/skills/discover.zig`: `Skill` (new field `inside`), new `now_outside_text`, `one` (sets `inside`), `load` (the re-check)
- Modify: `src/agent/hooks_glue.zig`: `stopContinues` (cancel check after `fireOrNote`)
- Modify: `src/agent/test_loop.zig`: `RecordingSurface` (new field `cancel_on_hook_notice`, set in `onHookNotice`)
- Test: `src/agent/loop_compact_test.zig` (R18), `src/skills/discover.zig` (R19, in-file tests), `src/agent/loop_hooks_test.zig` (R20)

**Interfaces:**
- Consumes:
  - `compactor.run.Charge = struct { model: []const u8, usage: chat.Usage }`; `compactor.run.compact(ctx: Ctx, arena: std.mem.Allocator, focus: []const u8) !Outcome`; private `logCharges(ctx: Ctx, charges: []const Charge) !void` (already called on the cancel path).
  - `agent/compact.zig`: private `charge(t: *Turn, result: *TurnResult, charges: []const compactor.run.Charge) void` (adds to `result.usage` and calls `t.surface.onCompactionUsage`, which feeds the UI's ledger and `/cost`); `pub fn compactNow(t: *Turn, focus: []const u8) !TurnResult`.
  - `test_loop.LoopHarness`: `init(script, max_steps, list) !*LoopHarness`, `turn() *Turn`, `cancelAfterMs(ms)`, `sessionLog() ![]u8`, `addHook(event, matcher, script, project) !void`, fields `cfg`, `cancel`, `history`, `history_arena`, `surface_state` (`RecordingSurface`, with `compaction_charges: u32` and `hookLines()`).
  - `session.replay.load(arena, log_bytes) !History` with `History.records: []const UsageRecord` (`UsageRecord.model`, `.usage`).
  - `skills.discover`: private `realPath(a, io, path) error{ OutOfMemory, Canceled }!?[]const u8`, private `below(path, folder_) bool`, `Fixture` (`init`, `skill`, `find_`, `tmp`, `arena`, `base`).
  - `hooks_glue.stopContinues(t: *Turn, a: std.mem.Allocator, final: bool) !bool`; `fireOrNote` shows each hook's `systemMessage` through `noteFrom` → `t.surface.onHookNotice` before it returns.
- Produces:
  - `compactor.run.Outcome = union(enum) { nothing, summarised: Done, stubbed: Done, failed: Failed, cancelled: []const Charge }`;
  - `skills.discover.Skill.inside: ?[]const u8 = null` (the real project root for a project skill; null for a user skill);
  - `skills.discover.now_outside_text = "SKILL.md is now outside the project"`;
  - `test_loop.RecordingSurface.cancel_on_hook_notice: ?*std.atomic.Value(bool) = null`.

- [ ] **Step 1: Write the failing R18 test**

In `src/agent/loop_compact_test.zig`, add below `const compact = @import("compact.zig");`:

```zig
const session = @import("../session/session.zig");
```

Append to `src/agent/loop_compact_test.zig`:

```zig
test "C1 R18: a compaction cancelled after a request charges it to the turn and the ledger, and a replay counts it once" {
    // The summary model answers with usage and no text ("the answer was empty"); the current
    // model's retry then waits until the cancel.
    const h = try LoopHarness.init(
        "{\"text\":\"A\"}\n{\"text\":\"B\"}\n{\"text\":\"C\"}\n" ++
            "{\"usage\":{\"input_tokens\":7,\"output_tokens\":3}}\n" ++
            "{\"sleep_ms\":30000,\"text\":\"late\"}\n",
        10,
        &.{},
    );
    defer h.deinit();
    h.cfg.compaction.auto = false;
    h.cfg.compaction.model = "fake/small";
    _ = try turns(h, &.{ "one", "two", "three" });
    h.cancelAfterMs(300);
    const r = try compact.compactNow(h.turn(), "");
    try std.testing.expectEqual(loop.TurnResult.Status.cancelled, r.status);
    // In the turn's usage and on the surface (the UI's ledger, so `/cost` shows it at once).
    try std.testing.expectEqual(@as(u64, 7), r.usage.input_tokens);
    try std.testing.expectEqual(@as(u64, 3), r.usage.output_tokens);
    try std.testing.expectEqual(@as(u32, 1), h.surface_state.compaction_charges);
    // The log holds the one usage record; a resume replays it once.
    const log = try h.sessionLog();
    try std.testing.expectEqual(@as(usize, 0), try count(h, "{\"compaction\":"));
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, log, "\"model\":\"fake/small\"}}"));
    var arena = std.heap.ArenaAllocator.init(h.gpa);
    defer arena.deinit();
    const replayed = try session.replay.load(arena.allocator(), log);
    var small: usize = 0;
    for (replayed.records) |rec| if (std.mem.eql(u8, rec.model, "fake/small")) {
        small += 1;
        try std.testing.expectEqual(@as(u64, 7), rec.usage.input_tokens);
    };
    try std.testing.expectEqual(@as(usize, 1), small);
}
```

- [ ] **Step 2: Run it to see it fail**

Run: `zig build test -Dtest-filter="C1 R18" --summary failures`
Expected: FAIL: `expected 7, found 0` (the cancel path logs the charge but gives the turn nothing).

- [ ] **Step 3: Carry the charges on `cancelled`**

In `src/compactor/run.zig`, replace the `Outcome` line and the doc comment and first line of `compact`:

```zig
/// `cancelled`: the requests made before the cancel; each is in the log already, as a usage
/// record with its model (C1 R18). Empty when the cancel came before any request.
pub const Outcome = union(enum) { nothing, summarised: Done, stubbed: Done, failed: Failed, cancelled: []const Charge };

/// Compacts `ctx.history` for the limit of `ctx.model_ref`, with `focus` (the text of
/// `/compact`) in the request. Strings of the outcome live in `arena`. History and log change
/// only for `summarised` and `stubbed`; for `failed` and `cancelled` the log gains only the
/// usage records of the requests made, and the outcome carries them. Old outputs stored as
/// blobs (R9) stay on disk whatever the outcome. Run it with the task's cancellation blocked:
/// the summary request is the one wait that is unblocked, and a cancel there gives `.cancelled`.
pub fn compact(ctx: Ctx, arena: std.mem.Allocator, focus: []const u8) !Outcome {
    if (ctx.cancel.load(.acquire)) return .{ .cancelled = &.{} };
```

and, inside the `for ([_][]const u8{ chosen, ctx.model_ref }) |m|` loop, replace the `.cancelled` prong of `switch (try send(ctx, arena, m, text, &charges))`:

```zig
            .cancelled => {
                try logCharges(ctx, charges.items);
                return .{ .cancelled = charges.items };
            },
```

In `src/agent/compact.zig`, `run`, replace the `.cancelled` prong of `switch (out)`:

```zig
        .cancelled => |charges| {
            // C1 R18: the requests made before the cancel are paid for; the log has them already.
            charge(t, result, charges);
            result.status = .cancelled;
            return .stop;
        },
```

In `src/agent/compactor_run_test.zig`, in "R14: a cancel leaves the history and the log as they were", replace

```zig
    try std.testing.expectEqual(run.Outcome.cancelled, try run.compact(ctxOf(h), arena.allocator(), ""));
    try std.testing.expectEqual(three_turns.len, h.history.items.len);
```

with

```zig
    // The request was cut off before its usage came: no charge.
    try std.testing.expectEqual(@as(usize, 0), (try run.compact(ctxOf(h), arena.allocator(), "")).cancelled.len);
    try std.testing.expectEqual(three_turns.len, h.history.items.len);
```

and in the same test replace

```zig
    try std.testing.expectEqual(run.Outcome.cancelled, try run.compact(ctxOf(h), arena.allocator(), ""));
}
```

with

```zig
    try std.testing.expectEqual(@as(usize, 0), (try run.compact(ctxOf(h), arena.allocator(), "")).cancelled.len);
}
```

In "R14: a cancel after a failed attempt logs that attempt's charge, and nothing else changes", replace

```zig
    try std.testing.expectEqual(run.Outcome.cancelled, try run.compact(ctxOf(h), arena.allocator(), ""));
```

with

```zig
    const charges = (try run.compact(ctxOf(h), arena.allocator(), "")).cancelled;
    try std.testing.expectEqual(@as(usize, 1), charges.len);
    try std.testing.expectEqualStrings("fake/small", charges[0].model);
```

- [ ] **Step 4: Run the R18 and compaction tests**

Run: `zig build test -Dtest-filter="C1 R18" --summary failures`
Expected: PASS.
Run: `zig build test -Dtest-filter="R14" --summary failures`
Expected: PASS (the two compactor R14 tests and the loop's "R14: Esc during a turn's compaction …").

- [ ] **Step 5: Write the failing R19 test**

Append to `src/skills/discover.zig` (after "R29: load reads the file again …"):

```zig
test "C1 R19: a project skill whose SKILL.md now links outside the root fails to load; a user skill may link anywhere" {
    var f = try Fixture.init();
    defer f.deinit();
    const io = std.testing.io;
    const a = f.arena.allocator();
    try f.skill("repo/.cx/skills", "p", "p", "project");
    try f.skill("home/skills", "u", "u", "user");
    try f.skill("elsewhere", "x", "x", "outside");
    var s = try f.find_();
    defer s.deinit();
    const p = s.get("p").?;
    const u = s.get("u").?;
    try std.testing.expect(p.inside != null);
    try std.testing.expect(u.inside == null);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualStrings("Body of p\n", (try load(arena.allocator(), io, p)).body);
    // After discovery, both files are swapped for links to a file outside the project.
    const outside = try std.fs.path.join(a, &.{ f.base, "elsewhere/x/SKILL.md" });
    for ([_][]const u8{ "repo/.cx/skills/p/SKILL.md", "home/skills/u/SKILL.md" }) |file| {
        try f.tmp.dir.deleteFile(io, file);
        try f.tmp.dir.symLink(io, outside, file, .{});
    }
    try std.testing.expectEqualStrings(now_outside_text, (try load(arena.allocator(), io, p)).failed);
    try std.testing.expectEqualStrings("Body of x\n", (try load(arena.allocator(), io, u)).body);
}
```

- [ ] **Step 6: Run it to see it fail**

Run: `zig build test -Dtest-filter="C1 R19" --summary failures`
Expected: FAIL to compile: `no field named 'inside' in struct 'skills.discover.Skill'` and `use of undeclared identifier 'now_outside_text'`.

- [ ] **Step 7: Re-check containment in `load`**

In `src/skills/discover.zig`, add the field at the end of `Skill`:

```zig
    origin: Origin,
    /// C1 R19: the real project root, for a project's skill: `load` checks that `SKILL.md` is
    /// still inside it. Null for a user skill (`~/.cx/skills`), which may link anywhere.
    inside: ?[]const u8 = null,
};
```

Below `pub const too_large_text = …;` add:

```zig
pub const now_outside_text = "SKILL.md is now outside the project";
```

In `one`, replace the append of the skill:

```zig
    try f.skills.append(a, .{ .name = try a.dupe(u8, front.name), .description = line, .dir = dir, .file = file, .origin = origin, .inside = inside });
```

Replace `load`:

```zig
/// R29: `SKILL.md` read again, the body without front matter. C1 R19: a project skill's file is
/// first resolved again and must still be inside the real project root, as discovery checked.
pub fn load(a: std.mem.Allocator, io: std.Io, skill: Skill) error{ OutOfMemory, Canceled }!Loaded {
    // A file that no longer resolves fails below, when it is read.
    if (skill.inside) |root| if (try realPath(a, io, skill.file)) |real| if (!below(real, root))
        return .{ .failed = now_outside_text };
    const text = shared.regular_file.readAlloc(io, skill.file, a, max_file_bytes + 1) catch |e| return switch (e) {
        error.Canceled => error.Canceled,
        error.OutOfMemory => error.OutOfMemory,
        error.StreamTooLong => .{ .failed = too_large_text },
        else => .{ .failed = try std.fmt.allocPrint(a, "{t}", .{e}) },
    };
    return .{ .body = frontmatter.body(text) };
}
```

- [ ] **Step 8: Run the skill tests**

Run: `zig build test -Dtest-filter="C1 R19" --summary failures`
Expected: PASS.
Run: `zig build test -Dtest-filter="R29: load reads the file again" --summary failures`
Expected: PASS.
Run: `zig build test -Dtest-filter="R27: a project's links outside the root" --summary failures`
Expected: PASS (and the build as a whole compiles: the literals in `skills/index.zig`, `ui/extension_commands.zig`, `tools/skill_tool.zig` and `acp/commands.zig` keep compiling through the default).

- [ ] **Step 9: Write the failing R20 test**

In `src/agent/test_loop.zig`, add to `RecordingSurface`, after `last_task_id_len: usize = 0,`:

```zig
    /// C1 R20: when set, the first hook line sets this flag, as Esc would while a hook's
    /// system message is shown: after the hooks fired, before their outcome is used.
    cancel_on_hook_notice: ?*std.atomic.Value(bool) = null,
```

and make `onHookNotice` begin with the store:

```zig
    pub fn onHookNotice(ctx: *anyopaque, text: []const u8) void {
        const self = of(ctx);
        if (self.cancel_on_hook_notice) |c| c.store(true, .release);
        const n = @min(text.len, self.hook_lines.len -| self.hook_lines_len -| 1);
```

(the rest of `onHookNotice` is unchanged).

Append to `src/agent/loop_hooks_test.zig`:

```zig
const block_with_message = "printf '%s\\n' '{\"decision\":\"block\",\"reason\":\"keep going\",\"systemMessage\":\"stopping now\"}'\n";

test "C1 R20: a Stop block that comes after a cancel stores no feedback and does not continue the turn" {
    // Without a cancel, the same hook continues the turn: the check below is not vacuous.
    {
        const h = try LoopHarness.init("", 10, &.{});
        defer h.deinit();
        try h.addHook(.Stop, "", block_with_message, false);
        var arena = std.heap.ArenaAllocator.init(h.gpa);
        defer arena.deinit();
        try std.testing.expect(try hooks_glue.stopContinues(h.turn(), arena.allocator(), false));
        try std.testing.expectEqual(@as(usize, 1), h.history.items.len);
    }
    const h = try LoopHarness.init("", 10, &.{});
    defer h.deinit();
    try h.addHook(.Stop, "", block_with_message, false);
    // The cancel lands once the hook has run and blocked, while its system message is shown.
    h.surface_state.cancel_on_hook_notice = &h.cancel;
    const log_before = try h.sessionLog();
    var arena = std.heap.ArenaAllocator.init(h.gpa);
    defer arena.deinit();
    const t = h.turn();
    try std.testing.expect(!try hooks_glue.stopContinues(t, arena.allocator(), false));
    try std.testing.expect(h.cancel.load(.acquire));
    try expectHas(h.surface_state.hookLines(), "hook: stopping now");
    try std.testing.expectEqual(@as(u32, 0), t.hook_turn.stop_continues);
    try std.testing.expectEqual(@as(usize, 0), h.history.items.len);
    try std.testing.expectEqualStrings(log_before, try h.sessionLog());
    try expectLacks(try h.sessionLog(), "hook_output");
}
```

- [ ] **Step 10: Run it to see it fail**

Run: `zig build test -Dtest-filter="C1 R20" --summary failures`
Expected: FAIL: the second `stopContinues` returns true (`expected false`): the block's feedback was stored after the cancel.

- [ ] **Step 11: Check the cancel after the hooks fire**

In `src/agent/hooks_glue.zig`, `stopContinues`, replace

```zig
    const out = try fireOrNote(t, a, specific, null);
    if (out.stop) |r| {
```

with

```zig
    const out = try fireOrNote(t, a, specific, null);
    // C1 R20: Esc while the hooks ran: the turn ends cancelled, so a block stores no feedback.
    if (t.cancel.load(.acquire)) return false;
    if (out.stop) |r| {
```

and change the doc comment's last sentence to: `On the `final` step, or after a cancel while the hooks ran (C1 R20), a block stores nothing.`

- [ ] **Step 12: Run the hook tests**

Run: `zig build test -Dtest-filter="C1 R20" --summary failures`
Expected: PASS.
Run: `zig build test -Dtest-filter="R21" --summary failures`
Expected: PASS (M2c R21's Stop tests and M3b R26's SubagentStop tests).

- [ ] **Step 13: Check the sizes**

Run: `wc -l src/compactor/run.zig src/agent/compact.zig src/skills/discover.zig src/agent/hooks_glue.zig src/agent/test_loop.zig src/agent/loop_compact_test.zig src/agent/loop_hooks_test.zig src/agent/compactor_run_test.zig`
Expected: about 264, 140, 455, 346, 400, 246, 645, 315; none over 1,500.

- [ ] **Step 14: Run `task ci` and commit**

Run: `task ci`
Expected: exit 0.

```bash
git add src/compactor/run.zig src/agent/compact.zig src/agent/compactor_run_test.zig src/agent/loop_compact_test.zig src/skills/discover.zig src/agent/hooks_glue.zig src/agent/test_loop.zig src/agent/loop_hooks_test.zig
git commit -m "fix(agent): a cancelled compaction charges its requests; a project skill's SKILL.md is checked again on load; a Stop block after a cancel stores nothing (C1 R18, R19, R20)

Claude-Session: https://claude.ai/code/session_013kg9L3isTJdk8x68gw6yuv"
```

---

### Task 12: MCP: `destroyConn` stops waiting after 5 s, and a request with a bad id gets -32600

**Implements:** R21, R22

**Files:**
- Modify: `src/mcp/manager.zig`: new `destroy_wait_ms`; `Manager.destroyConn` (deadline, then shut the transport down, mark `leaks`, free nothing)
- Modify: `src/shared/jsonrpc.zig`: new `badIdRequest`
- Modify: `src/mcp/jsonrpc.zig`: re-export `badIdRequest` and `invalid_request`; the `fuzz: mcp_messages` test calls `badIdRequest`, one new seed
- Modify: `src/mcp/client.zig`: the module doc comment's first lines; `Client.deliver` (answers a bad-id request); new private `Client.queue`
- Test: `src/mcp/manager_test.zig` (R21), `src/shared/jsonrpc.zig` and `src/mcp/client.zig` (in-file R22 tests), `src/mcp/client_test.zig` (R22 over stdio)

**Interfaces:**
- Consumes:
  - `manager.Manager` fields `mutex: Io.Mutex`, `servers: []Server` (`Server.conn: ?*Conn`), `leaks: std.atomic.Value(bool)`; `Conn.calls: usize` (under the manager's mutex), `Conn.client: client.Client`, `Conn.stdio: ?*stdio.Stdio`, `Conn.http: ?*http.Http`; `Manager.init(gpa, io, env, net, user, project) error{OutOfMemory}!Manager`, `start(places, trusted)`, `shutdown()`, `leaked() bool`.
  - `client.awakeMs(io: Io) u64`; `client.Client.close(c, reason)`, `closedReason(c, a) error{OutOfMemory}!?[]const u8`, `isClosed(c) bool`; `client.max_id_bytes = 1024`, `client.max_outbox = 64`.
  - `stdio.Stdio.shutdown(self) void` (closes stdin, waits the grace, kills the group, awaits its tasks; `leaked` set when a writer is stuck); `http.Http.shutdown(h) void`, `isLeaked(h) bool`.
  - `manager_test.zig`: `Rig` (`init`, `server`, `places`, `a`, `waitState`, `deinit`, field `m`, `env`), `startedGroupsGone(r: *Rig) !usize`.
  - `client_test.zig`: `Conn.start(p: *support.Place, script) !*Conn`, `connect(timeout_ms) !client.Catalog`, `failure(timeout_ms) ![]const u8`, `stop()`; `support.Place` (`init`, `deinit`, `arena`, `waitLog(needle, ms) ![]const u8`). The fake MCP server's script field `raw_line` (a line written to stdout at start) and `log`.
  - `shared.jsonrpc`: `parse`, `errorResponse(a, id_json, code, message) error{OutOfMemory}![]u8`, `invalid_request: i64 = -32600`, `max_message_bytes`, `max_message_depth`, `nestedOver(bytes, max) bool`.
- Produces:
  - `mcp.manager.destroy_wait_ms = 5000`;
  - `shared.jsonrpc.badIdRequest(a: std.mem.Allocator, bytes: []const u8) error{OutOfMemory}!?[]const u8`: for bytes that `parse` refused, the id's JSON text when the message is a request (`jsonrpc` "2.0", a non-empty string `method`, an `id`) whose id is neither a string nor an integer; null for anything else;
  - `mcp.jsonrpc.badIdRequest`, `mcp.jsonrpc.invalid_request` (re-exports).

- [ ] **Step 1: Write the failing R21 test**

Append to `src/mcp/manager_test.zig`:

```zig
test "C1 R21: destroyConn waits 5 s for a call that never ends, then ends the server, leaks the connection and frees nothing" {
    // The manager's memory is its own, freed at the end in one go: what the leak keeps is never
    // reported by the test allocator, and stays valid until then.
    var leaky = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer leaky.deinit();
    const r = try Rig.init();
    defer r.deinit();
    r.m = try manager.Manager.init(leaky.allocator(), io, &r.env, null, &.{try r.server("s", "{\"log\":\"LOG\",\"linger_ms\":30000}", false)}, &.{});
    try r.m.start(r.places(), false);
    _ = try r.waitState("s", .ready, 5000);
    // A call that never ends: it holds the connection, as `Manager.call` does, and never lets go.
    r.m.mutex.lockUncancelable(io);
    const c = r.m.servers[0].conn.?;
    c.calls += 1;
    r.m.mutex.unlock(io);
    const Shut = struct {
        fn go(m: *manager.Manager, done: *std.atomic.Value(bool)) void {
            m.shutdown();
            done.store(true, .release);
        }
    };
    var done: std.atomic.Value(bool) = .init(false);
    const t0 = Io.Timestamp.now(io, .awake).toMilliseconds();
    var f = try io.concurrent(Shut.go, .{ &r.m, &done });
    while (!done.load(.acquire) and Io.Timestamp.now(io, .awake).toMilliseconds() - t0 < 8000)
        try io.sleep(.fromMilliseconds(10), .awake);
    const took = Io.Timestamp.now(io, .awake).toMilliseconds() - t0;
    if (!done.load(.acquire)) {
        // The wait has no end: let the call go so that the test itself can end.
        r.m.mutex.lockUncancelable(io);
        c.calls -= 1;
        r.m.mutex.unlock(io);
        f.await(io);
        return error.Timeout;
    }
    f.await(io);
    try std.testing.expect(took >= manager.destroy_wait_ms - 100);
    try std.testing.expect(took < 6000);
    try std.testing.expect(r.m.leaked());
    // The server was ended all the same.
    try std.testing.expectEqual(@as(usize, 1), try startedGroupsGone(r));
    // The stuck call returns now: its connection and client are still there.
    try std.testing.expectEqualStrings("the server was shut down", (try c.client.closedReason(r.a())).?);
    r.m.mutex.lockUncancelable(io);
    c.calls -= 1;
    r.m.mutex.unlock(io);
}
```

- [ ] **Step 2: Run it to see it fail**

Run: `zig build test -Dtest-filter="C1 R21" --summary failures`
Expected: FAIL to compile: `root source file struct 'mcp.manager' has no member named 'destroy_wait_ms'`.

- [ ] **Step 3: Give `destroyConn` its deadline**

In `src/mcp/manager.zig`, above `const Conn = struct {`, add:

```zig
/// C1 R21: how long `destroyConn` waits for calls to end after `close`.
pub const destroy_wait_ms = 5000;
```

Replace `destroyConn` and its doc comment:

```zig
    /// Off the lock. `close` first: it wakes every call waiting for a reply or stuck in a write
    /// (`Client.sendWatched` sees it), and refuses every later request, so that once `calls`
    /// is 0 nothing reaches the `Stdio` that `destroy` frees. C1 R21: a call that still holds
    /// the connection after `destroy_wait_ms` keeps it: the transport is shut down (the process
    /// group or the connection ends), the manager is marked leaked, and nothing is freed, so the
    /// call still has valid memory when it returns.
    fn destroyConn(m: *Manager, c: *Conn) void {
        const was = m.io.swapCancelProtection(.blocked);
        defer _ = m.io.swapCancelProtection(was);
        c.client.close("the server was shut down");
        const until = client.awakeMs(m.io) + destroy_wait_ms;
        const ended = while (true) {
            m.mutex.lockUncancelable(m.io);
            const n = c.calls;
            m.mutex.unlock(m.io);
            if (n == 0) break true;
            if (client.awakeMs(m.io) >= until) break false;
            m.io.sleep(.fromMilliseconds(10), .awake) catch {};
        };
        if (!ended) {
            if (c.stdio) |p| p.shutdown();
            if (c.http) |h| h.shutdown();
            m.leaks.store(true, .release);
            return;
        }
        // A transport that had to leave a stuck task keeps its memory; the process must then end
        // through `std.process.exit` (`leaked`).
        if (c.stdio) |p| {
            p.shutdown();
            if (p.leaked) m.leaks.store(true, .release);
            p.destroy();
        }
        if (c.http) |h| {
            h.shutdown();
            if (h.isLeaked()) m.leaks.store(true, .release);
            h.destroy();
        }
        c.client.deinit();
        c.arena.deinit();
        m.gpa.destroy(c);
    }
```

In the doc comment of `leaked`, replace its first line with:

```zig
    /// R17: whether a server's transport had to leave a task stuck where no cancel reaches it
    /// (a stdio write to a pipe a stray process holds open, an HTTP host lookup), or (C1 R21) a
    /// call still held a connection `destroy_wait_ms` after it was closed.
```

(the rest of that comment is unchanged).

- [ ] **Step 4: Run the manager tests**

Run: `zig build test -Dtest-filter="C1 R21" --summary failures`
Expected: PASS (in about 5.1 s).
Run: `zig build test -Dtest-filter="R17" --summary failures`
Expected: PASS (the shutdown tests and "a call waiting at shutdown is woken": a woken call lets go well inside 5 s).

- [ ] **Step 5: Write the failing R22 tests**

Append to `src/shared/jsonrpc.zig`:

```zig
test "C1 R22: badIdRequest gives the id of a request whose id is not a string or an integer" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("1.5", (try badIdRequest(a, "{\"jsonrpc\":\"2.0\",\"id\":1.5,\"method\":\"ping\"}")).?);
    try testing.expectEqualStrings("true", (try badIdRequest(a, "{\"jsonrpc\":\"2.0\",\"id\":true,\"method\":\"m\"}")).?);
    try testing.expectEqualStrings("null", (try badIdRequest(a, "{\"jsonrpc\":\"2.0\",\"id\":null,\"method\":\"m\"}")).?);
    try testing.expectEqualStrings("{}", (try badIdRequest(a, "{\"jsonrpc\":\"2.0\",\"id\":{},\"method\":\"m\"}")).?);
    for ([_][]const u8{
        // Good ids: `parse` takes these.
        "{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"m\"}",
        "{\"jsonrpc\":\"2.0\",\"id\":\"s\",\"method\":\"m\"}",
        // Not requests.
        "{\"jsonrpc\":\"2.0\",\"method\":\"m\"}",
        "{\"jsonrpc\":\"2.0\",\"id\":1.5,\"result\":{}}",
        "{\"jsonrpc\":\"2.0\",\"id\":1.5,\"method\":\"\"}",
        "{\"jsonrpc\":\"2.0\",\"id\":1.5,\"method\":3}",
        "{\"jsonrpc\":\"1.0\",\"id\":1.5,\"method\":\"m\"}",
        "{\"id\":1.5,\"method\":\"m\"}",
        "[1]",
        "not json",
        "",
        "{\"jsonrpc\":\"2.0\",\"id\":" ++ repeat("[", 200) ++ repeat("]", 200) ++ ",\"method\":\"m\"}",
    }) |bytes| {
        errdefer std.debug.print("{s}\n", .{bytes});
        try testing.expect(try badIdRequest(a, bytes) == null);
    }
}
```

In `src/mcp/client.zig`, append after "R19, R30: an answer whose id is over 1 KiB is not queued":

```zig
test "C1 R22: a server request whose id is not a string or an integer gets -32600 with a null id; the server is not failed" {
    var m: Memory = .{};
    defer m.deinit();
    var c: Client = .init(std.testing.allocator, std.testing.io, "s");
    defer c.deinit();
    try std.testing.expect(c.deliver("{\"jsonrpc\":\"2.0\",\"id\":1.5,\"method\":\"sampling/createMessage\"}"));
    try std.testing.expect(c.deliver("{\"jsonrpc\":\"2.0\",\"id\":true,\"method\":\"ping\"}"));
    // An odd id over 1 KiB is dropped, as an answer with a long id is.
    try std.testing.expect(c.deliver("{\"jsonrpc\":\"2.0\",\"id\":[" ++ @import("fuzz_seed").repeat("1,", 600) ++ "1],\"method\":\"ping\"}"));
    // Not JSON-RPC at all: the server fails, as before.
    try std.testing.expect(!c.deliver("not json"));
    try std.testing.expect(!c.deliver("{\"jsonrpc\":\"2.0\",\"id\":1.5}"));
    c.attach(m.transport());
    try std.testing.expectEqual(@as(usize, 2), m.sent.items.len);
    for (m.sent.items) |sent| try std.testing.expectEqualStrings("{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32600,\"message\":\"Invalid Request\"}}", sent);
    try std.testing.expect(!c.isClosed());
}
```

Append to `src/mcp/client_test.zig`:

```zig
test "C1 R22: over stdio, a request with an id of 1.5 or true is answered -32600 and the server stays ready; a line that is not JSON still fails it" {
    for ([_][]const u8{ "1.5", "true" }) |id| {
        var p = try support.Place.init();
        defer p.deinit();
        const a = p.arena.allocator();
        const line = try std.fmt.allocPrint(a, "{{\"jsonrpc\":\"2.0\",\"id\":{s},\"method\":\"sampling/createMessage\"}}", .{id});
        const k = try Conn.start(&p, try std.fmt.allocPrint(a, "{{\"log\":\"LOG\",\"raw_line\":{f}}}", .{std.json.fmt(line, .{})}));
        defer k.stop();
        _ = try k.connect(5000);
        _ = try p.waitLog("{\"jsonrpc\":\"2.0\",\"id\":null,\"error\":{\"code\":-32600,\"message\":\"Invalid Request\"}}", 5000);
        try std.testing.expect(!k.client.isClosed());
        const res = try k.client.call(k.arena.allocator(), "echo", "{}", null);
        try std.testing.expect(!res.failed);
    }
    var p = try support.Place.init();
    defer p.deinit();
    const k = try Conn.start(&p, "{\"raw_line\":\"not json\",\"linger_ms\":30000}");
    defer k.stop();
    _ = try k.failure(5000);
    try std.testing.expectEqualStrings("protocol error: the server sent a line that is not a JSON-RPC message", (try k.client.closedReason(k.arena.allocator())).?);
}
```

- [ ] **Step 6: Run them to see them fail**

Run: `zig build test -Dtest-filter="C1 R22" --summary failures`
Expected: FAIL to compile: `use of undeclared identifier 'badIdRequest'` in `src/shared/jsonrpc.zig`. (With only that test removed, the `client.zig` test fails on `c.deliver(… "id":1.5 …)` returning false, and the `client_test.zig` one with `connect failed`.)

- [ ] **Step 7: Write `badIdRequest`**

In `src/shared/jsonrpc.zig`, below `refusalCode`, add:

```zig
/// C1 R22: for bytes that `parse` refused, the id's JSON text when they are a request
/// (`jsonrpc` "2.0", a non-empty string `method`, an `id`) whose id is neither a string nor an
/// integer; null for anything else. The caller answers `invalid_request` with a null id, and
/// judges the id's size by the text.
pub fn badIdRequest(a: std.mem.Allocator, bytes: []const u8) error{OutOfMemory}!?[]const u8 {
    if (bytes.len > max_message_bytes or nestedOver(bytes, max_message_depth)) return null;
    const v = std.json.parseFromSliceLeaky(std.json.Value, a, bytes, .{ .duplicate_field_behavior = .use_last }) catch |e|
        return if (e == error.OutOfMemory) error.OutOfMemory else null;
    if (v != .object) return null;
    const o = v.object;
    const version = o.get("jsonrpc") orelse return null;
    if (version != .string or !std.mem.eql(u8, version.string, "2.0")) return null;
    const m = o.get("method") orelse return null;
    if (m != .string or m.string.len == 0) return null;
    const id = o.get("id") orelse return null;
    if (id == .string or id == .integer) return null;
    return try std.json.Stringify.valueAlloc(a, id, .{});
}
```

In `src/mcp/jsonrpc.zig`, below `pub const method_not_found = rpc.method_not_found;`, add:

```zig
pub const invalid_request = rpc.invalid_request;
```

and below `pub const errorResponse = rpc.errorResponse;`:

```zig
pub const badIdRequest = rpc.badIdRequest;
```

- [ ] **Step 8: Answer a bad-id request in `deliver`**

In `src/mcp/client.zig`, change the module doc comment's lines 2–3 to:

```zig
//! 1; at most 64 wait at once. Each message from the server goes to `deliver`: a response wakes
//! its request, a `ping` is answered, any other request gets -32601, a request whose id is not a
//! string or an integer gets -32600 with a null id (C1 R22), `list_changed` is noted.
```

Replace `deliver` with:

```zig
    /// One message from the server. False: it is not a JSON-RPC message (or cx ran out of
    /// memory), and the server fails. C1 R22: a request with an id that is not a string or an
    /// integer is answered -32600 with a null id, and the server goes on.
    pub fn deliver(c: *Client, bytes: []const u8) bool {
        var arena = std.heap.ArenaAllocator.init(c.gpa);
        defer arena.deinit();
        const msg = jsonrpc.parse(arena.allocator(), bytes) catch |e| {
            if (e != error.Invalid) return false;
            const id_json = (jsonrpc.badIdRequest(arena.allocator(), bytes) catch return false) orelse return false;
            // Dropped, as an answer with a long id is.
            if (id_json.len > max_id_bytes) return true;
            return c.queue(jsonrpc.errorResponse(c.gpa, "null", jsonrpc.invalid_request, "Invalid Request") catch return false);
        };
        switch (msg) {
            .request => |r| {
                // Malformed for MCP (an id is a string or a number): dropped, not answered.
                if (r.id_json.len > max_id_bytes) return true;
                const answer = (if (std.mem.eql(u8, r.method, "ping"))
                    jsonrpc.response(c.gpa, r.id_json, "{}")
                else
                    jsonrpc.errorResponse(c.gpa, r.id_json, jsonrpc.method_not_found, "Method not found")) catch return false;
                return c.queue(answer);
            },
            .notification => |n| if (std.mem.eql(u8, n.method, "notifications/tools/list_changed")) c.list_changed.store(true, .release),
            .result => |r| c.wake(r.id, bytes),
            .failure => |f| c.wake(f.id, bytes),
        }
        return true;
    }

    /// `answer` (owned, from `c.gpa`) into the outbox, or dropped past `max_outbox`. False when
    /// memory ran out.
    fn queue(c: *Client, answer: []u8) bool {
        c.mutex.lockUncancelable(c.io);
        defer c.mutex.unlock(c.io);
        if (c.outbox.items.len >= max_outbox) {
            c.gpa.free(answer);
            return true;
        }
        c.outbox.append(c.gpa, answer) catch {
            c.gpa.free(answer);
            return false;
        };
        return true;
    }
```

- [ ] **Step 9: Run the R22 tests**

Run: `zig build test -Dtest-filter="C1 R22" --summary failures`
Expected: PASS.
Run: `zig build test -Dtest-filter="R19" --summary failures`
Expected: PASS (ping, -32601, the outbox cap and the long-id drop are unchanged).

- [ ] **Step 10: Run `badIdRequest` in the `mcp_messages` fuzz target**

In `src/mcp/jsonrpc.zig`, test "fuzz: mcp_messages", replace

```zig
            const m = parse(a, bytes) catch |e| return testing.expect(e == error.Invalid);
            switch (m) {
                .request => |r| {
                    try testing.expect(r.method.len > 0);
```

with

```zig
            const m = parse(a, bytes) catch |e| {
                try testing.expect(e == error.Invalid);
                // C1 R22: an odd id has some text and is never a string.
                if (try badIdRequest(a, bytes)) |id| {
                    try testing.expect(id.len > 0 and id[0] != '"');
                }
                return;
            };
            switch (m) {
                .request => |r| {
                    try testing.expect(r.method.len > 0);
                    // A request `parse` takes never counts as one with a bad id.
                    try testing.expect(try badIdRequest(a, bytes) == null);
```

and add a seed to the `slices(.{ … })` list, after the second entry:

```zig
        "{\"jsonrpc\":\"2.0\",\"id\":1.5,\"method\":\"ping\"}",
```

Run: `zig build test -Dtest-filter="fuzz: mcp_messages" --summary failures`
Expected: PASS (the seeds and the corpus run once).

- [ ] **Step 11: Check the sizes**

Run: `wc -l src/mcp/manager.zig src/mcp/manager_test.zig src/shared/jsonrpc.zig src/mcp/jsonrpc.zig src/mcp/client.zig src/mcp/client_test.zig`
Expected: about 990, 594, 245, 240, 830, 335; none over 1,500.

- [ ] **Step 12: Run `task ci` and commit**

Run: `task ci`
Expected: exit 0 (`scripts/check-fuzz-registry.py` passes: `mcp_messages` is registered already).

```bash
git add src/mcp/manager.zig src/mcp/manager_test.zig src/shared/jsonrpc.zig src/mcp/jsonrpc.zig src/mcp/client.zig src/mcp/client_test.zig
git commit -m "fix(mcp): destroyConn waits 5 s for calls, then leaks the connection; a server request with a bad id gets -32600 (C1 R21, R22)

Claude-Session: https://claude.ai/code/session_013kg9L3isTJdk8x68gw6yuv"
```

---

### Task 13: Worktree links both ways, `entryOf`'s order, and `--end-of-options`

**Implements:** R23, R24, R25

**Files:**
- Modify: `src/shared/paths.zig` — new `GitFile`, `parseGitFile`, private `linksBack`, `realOrNull`; `worktreeMain` (about lines 85-117) parses through `parseGitFile` and checks both links; the test "R14: worktreeMain finds the main folder of a linked worktree, and nothing for a plain repository" writes the entries' `gitdir` files; new tests and the `fuzz: worktree_gitdir` test at the end
- Modify: `src/fuzz_targets.zig` — import `shared/paths.zig`
- Modify: `tests/fuzz/targets.json` — the `worktree_gitdir` entry
- Create: `tests/fuzz/corpus/worktree_gitdir/seed-1.bin`
- Modify: `docs/orchestration/specs/2026-12-11-cx-architecture-design.md` — the "Later targets" line names `worktree_gitdir` (C1)
- Modify: `src/vcs/worktrees.zig` — `Worktrees.entryOf` (about lines 386-419); a new test at the end of the file
- Modify: `src/vcs/repo.zig` — `diff`, `diffCached`, `diffOf`, `redDiff`; new `end_of_options`, `diffArgv`, `redDiffArgv`
- Modify: `docs/workflows.md` — "## Before a run": one sentence naming git 2.24
- Test: `src/shared/paths.zig`, `src/vcs/worktrees.zig`, `src/vcs/repo_test.zig`

**Interfaces:**
- Consumes:
  - `regular_file.readAlloc(io: std.Io, path: []const u8, gpa: std.mem.Allocator, limit: usize) ![]u8` (`src/shared/regular_file.zig`); `regular_file.makePipe(path) !void` (tests).
  - `std.Io.Dir.realPathFileAbsoluteAlloc(io, path, arena)` (as `programPath` uses it); `std.Io.Dir.cwd().statFile(io, path, .{})` (`.kind`).
  - `paths.below(path, folder) bool`.
  - `process.run(gpa, io, opts: RunOptions) !RunResult` (`src/shared/process.zig`; `RunOptions{ .argv, .cwd, .env, .timeout_ms, .max_output_bytes }`, `RunResult{ .exit_code: ?u8, .output: []u8, … }`), tests only.
  - `@import("fuzz_seed").slices(.{…})`, `@import("fuzz_corpus").<name>`, `std.testing.fuzz`, `std.testing.Smith.slice(buf) usize`.
  - `Worktrees.open(arena, git: *Git, project_root) Error!Worktrees`; private `Worktrees.entryOf(w, path) Error!?[]const u8`, `Worktrees.realOf`, `Worktrees.readSmall` (`src/vcs/worktrees.zig`).
  - `vcs.testing.TestRepo` (`init(with_commit)`, `sh`, `shOut`, `path`, `git()`, `base`, `root`, `tmp`, `arena`), `testing.commit`; `repo.head(g, a, dir) Error!?[]const u8`, `repo.max_diff_bytes`; `withIdentity()` and `has` in `src/vcs/repo_test.zig`.
  - `Git.run(g, arena, dir, args, kind) Error![]const u8` (`src/vcs/git.zig`).
- Produces:
  - `shared.paths.GitFile = enum { dot_git, gitdir }`;
  - `shared.paths.parseGitFile(text: []const u8, kind: GitFile) ?[]const u8`: the path a `.git` file (`gitdir: <path>`) or a worktree entry's `gitdir` file (`<path>`) names; a slice of `text`; null when it is not one non-empty line;
  - `shared.paths.worktreeMain` keeps its signature `(arena, io, real_root) error{ OutOfMemory, Canceled }!?[]const u8`;
  - `vcs.repo.diffArgv(a, opts: []const []const u8, stat: bool, revs: []const []const u8) error{OutOfMemory}![]const []const u8`;
  - `vcs.repo.redDiffArgv(a, base: []const u8, red: []const u8) error{OutOfMemory}![]const []const u8`.

- [ ] **Step 1: Write the failing tests for R23**

In `src/shared/paths.zig`, in the test "R14: worktreeMain finds the main folder of a linked worktree, and nothing for a plain repository", after the two `writeFile` calls of the `.git` files, add the entries' links back (the bare one relative, as git writes it with `worktree.useRelativePaths`):

```zig
    // C1 R23: each entry names the worktree's `.git` back.
    try tmp.dir.writeFile(io, .{ .sub_path = "main/.git/worktrees/tree/gitdir", .data = try std.fmt.allocPrint(a, "{s}/tree/.git\n", .{base}) });
    try tmp.dir.writeFile(io, .{ .sub_path = "bare.git/worktrees/w/gitdir", .data = "../../../w/.git\n" });
```

Append to the end of `src/shared/paths.zig`:

```zig
/// C1 R23: `/bin/sh -c line` in `dir` with git kept from the user's settings, as `vcs.testing`
/// does it (`shared` cannot import `vcs`).
fn gitSh(a: std.mem.Allocator, home: []const u8, dir: []const u8, line: []const u8) !void {
    var env: std.process.Environ.Map = .init(a);
    for ([_][2][]const u8{ .{ "PATH", "/usr/bin:/bin:/opt/homebrew/bin:/usr/local/bin" }, .{ "HOME", home }, .{ "GIT_CONFIG_GLOBAL", "/dev/null" }, .{ "GIT_CONFIG_NOSYSTEM", "1" } }) |v| try env.put(v[0], v[1]);
    const out = try @import("process.zig").run(a, std.testing.io, .{ .argv = &.{ "/bin/sh", "-c", line }, .cwd = dir, .env = &env, .timeout_ms = 60_000, .max_output_bytes = 1 << 16 });
    if (out.exit_code == null or out.exit_code.? != 0) {
        std.debug.print("{s}\n{s}\n", .{ line, out.output });
        return error.CommandFailed;
    }
}

const test_commit = "git -c user.name=a -c user.email=a@example.invalid commit -q";

test "C1 R23: worktreeMain gives the main folder of a worktree git made, and null for a .git file whose entry does not link back" {
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "main");
    try tmp.dir.createDirPath(io, "forged");
    try tmp.dir.createDirPath(io, "sys");
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    const main = try std.fs.path.join(a, &.{ base, "main" });
    try gitSh(a, base, main, "git -c init.defaultBranch=main init -q && echo one > a && git add a && " ++ test_commit ++ " -m one && git worktree add -q ../tree && git worktree add -q ../other");
    // A worktree that `git worktree add` made: both links hold.
    try std.testing.expectEqualStrings(main, (try worktreeMain(a, io, try std.fs.path.join(a, &.{ base, "tree" }))).?);
    // A `.git` file that names another worktree's entry: that entry's `gitdir` names `other`.
    try tmp.dir.writeFile(io, .{ .sub_path = "forged/.git", .data = try std.fmt.allocPrint(a, "gitdir: {s}/main/.git/worktrees/other\n", .{base}) });
    try std.testing.expectEqual(@as(?[]const u8, null), try worktreeMain(a, io, try std.fs.path.join(a, &.{ base, "forged" })));
    // A `.git` file that names a system folder: nothing there names it back.
    try tmp.dir.writeFile(io, .{ .sub_path = "sys/.git", .data = "gitdir: /usr/.git/worktrees/x\n" });
    try std.testing.expectEqual(@as(?[]const u8, null), try worktreeMain(a, io, try std.fs.path.join(a, &.{ base, "sys" })));
}

test "C1 R23: worktreeMain gives <common> for a worktree of a bare repository" {
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    try gitSh(a, base, base, "git -c init.defaultBranch=main init -q src && cd src && echo one > a && git add a && " ++ test_commit ++ " -m one && cd .. && git clone -q --bare src bare.git && git -C bare.git worktree add -q ../w");
    try std.testing.expectEqualStrings(try std.fs.path.join(a, &.{ base, "bare.git" }), (try worktreeMain(a, io, try std.fs.path.join(a, &.{ base, "w" }))).?);
}

test "C1 R23: worktreeMain gives null when the entry's gitdir is not a regular file" {
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "main/.git/worktrees/tree");
    try tmp.dir.createDirPath(io, "tree");
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.writeFile(io, .{ .sub_path = "tree/.git", .data = try std.fmt.allocPrint(a, "gitdir: {s}/main/.git/worktrees/tree\n", .{base}) });
    // Opening a pipe for reading waits for a writer: without the check this never returns.
    try regular_file.makePipe(try std.fs.path.join(a, &.{ base, "main/.git/worktrees/tree/gitdir" }));
    try std.testing.expectEqual(@as(?[]const u8, null), try worktreeMain(a, io, try std.fs.path.join(a, &.{ base, "tree" })));
}

test "C1 R23: parseGitFile takes one non-empty line, with gitdir: for a .git file" {
    try std.testing.expectEqualStrings("/r/.git/worktrees/x", parseGitFile("gitdir: /r/.git/worktrees/x\n", .dot_git).?);
    try std.testing.expectEqualStrings("../x", parseGitFile("  gitdir: ../x\r\n", .dot_git).?);
    try std.testing.expectEqualStrings("/r/tree/.git", parseGitFile("/r/tree/.git\n", .gitdir).?);
    try std.testing.expectEqual(@as(?[]const u8, null), parseGitFile("/r/tree/.git\n", .dot_git));
    try std.testing.expectEqual(@as(?[]const u8, null), parseGitFile("gitdir: \n", .dot_git));
    try std.testing.expectEqual(@as(?[]const u8, null), parseGitFile("\n", .gitdir));
    try std.testing.expectEqual(@as(?[]const u8, null), parseGitFile("/a\n/b\n", .gitdir));
    try std.testing.expectEqual(@as(?[]const u8, null), parseGitFile("/a\x00b", .gitdir));
}

test "fuzz: worktree_gitdir" {
    try std.testing.fuzz({}, struct {
        fn one(_: void, smith: *std.testing.Smith) !void {
            var buf: [4096]u8 = undefined;
            const bytes = buf[0..smith.slice(&buf)];
            const lo = @intFromPtr(bytes.ptr);
            for ([_]GitFile{ .dot_git, .gitdir }) |kind| if (parseGitFile(bytes, kind)) |p| {
                // One non-empty line, and a piece of the input.
                try std.testing.expect(p.len > 0);
                try std.testing.expect(std.mem.indexOfAny(u8, p, "\r\n\x00") == null);
                try std.testing.expect(@intFromPtr(p.ptr) >= lo and @intFromPtr(p.ptr) + p.len <= lo + bytes.len);
                if (kind == .dot_git) try std.testing.expect(std.mem.indexOf(u8, bytes, "gitdir: ") != null);
            };
        }
    }.one, .{ .corpus = &(@import("fuzz_seed").slices(.{ "gitdir: /r/main/.git/worktrees/x\n", "/r/tree/.git\n", "gitdir: ../../x\r\n" }) ++ @import("fuzz_corpus").worktree_gitdir.*) });
}
```

- [ ] **Step 2: Run the tests to see them fail**

Run: `zig build test -Dtest-filter="C1 R23" --summary failures`
Expected: FAIL to compile: `use of undeclared identifier 'parseGitFile'` (and `GitFile`; `fuzz_corpus` has no member `worktree_gitdir`).

- [ ] **Step 3: Register the fuzz target and its seed**

In `tests/fuzz/targets.json`, after the `lsp_frames` line, change the `lsp_frames` line's end to `},` and add:

```json
  {"name": "worktree_gitdir", "module": "cx", "test": "fuzz: worktree_gitdir", "iterations": 200000}
```

so the file ends:

```json
  {"name": "lsp_frames", "module": "cx", "test": "fuzz: lsp_frames", "iterations": 300000},
  {"name": "worktree_gitdir", "module": "cx", "test": "fuzz: worktree_gitdir", "iterations": 200000}
] }
```

Make the seed (the `std.testing.Smith` format: a little-endian `u32` length, then the bytes):

```bash
mkdir -p tests/fuzz/corpus/worktree_gitdir
python3 -c 'import struct,sys; b=b"gitdir: /home/u/repo/.git/worktrees/feature\n"; sys.stdout.buffer.write(struct.pack("<I", len(b)) + b)' > tests/fuzz/corpus/worktree_gitdir/seed-1.bin
```

In `src/fuzz_targets.zig`, after `_ = @import("shared/sanitize.zig");`, add:

```zig
    _ = @import("shared/paths.zig");
```

In `docs/orchestration/specs/2026-12-11-cx-architecture-design.md`, in the line that starts `- Later targets:`, replace `` `workflow_red_diff` (M4b-2).`` with:

```markdown
`workflow_red_diff` (M4b-2); C1 `worktree_gitdir`.
```

- [ ] **Step 4: Write the implementation of R23**

In `src/shared/paths.zig`, replace `worktreeMain` and its doc comment with:

```zig
/// C1 R23: what a git link file holds. `.git` in a linked worktree is `gitdir: <path>`; the
/// `gitdir` file in its entry `<common>/worktrees/<name>/` is `<path>`.
pub const GitFile = enum { dot_git, gitdir };

/// C1 R23: the path that a `.git` file or an entry's `gitdir` file names: one line, without the
/// spaces and line breaks around it; a slice of `text`. Null for anything else. Pure: the text
/// comes from the repository.
pub fn parseGitFile(text: []const u8, kind: GitFile) ?[]const u8 {
    const line = std.mem.trim(u8, text, " \r\n");
    const path = switch (kind) {
        .dot_git => if (std.mem.startsWith(u8, line, "gitdir: ")) line["gitdir: ".len..] else return null,
        .gitdir => line,
    };
    if (path.len == 0 or std.mem.indexOfAny(u8, path, "\r\n\x00") != null) return null;
    return path;
}

/// For a linked worktree, whose `.git` is a file `gitdir: <common>/worktrees/<name>`, the
/// repository's main folder: the folder that holds `<common>` when that is a `.git`, else
/// `<common>` (a bare repository). C1 R23: only when the link goes both ways: the entry's
/// `gitdir` file names `<real_root>/.git` (by real path), and, for a non-bare repository,
/// `<main>/.git` is a folder whose real path is `<common>`'s. Null for anything else, when it
/// cannot be read, and when the main folder is `/`, `real_root` or a folder above it, or under
/// macOS's `/.resolve/`.
pub fn worktreeMain(arena: std.mem.Allocator, io: std.Io, real_root: []const u8) error{ OutOfMemory, Canceled }!?[]const u8 {
    const dot_git = try std.fs.path.join(arena, &.{ real_root, ".git" });
    // Only a regular file: a `.git` that is a named pipe would block the opening for good (this
    // runs on the UI's `Load` task, Task 12). A folder (a plain repository), a missing file,
    // a device or a file of 4 KiB or more is no linked worktree.
    const text = regular_file.readAlloc(io, dot_git, arena, 4096) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Canceled => return error.Canceled,
        else => return null,
    };
    const given = parseGitFile(text, .dot_git) orelse return null;
    const git_dir = try std.fs.path.resolve(arena, &.{ real_root, given });
    const worktrees = std.fs.path.dirname(git_dir) orelse return null;
    if (!std.mem.eql(u8, std.fs.path.basename(worktrees), "worktrees")) return null;
    const common = std.fs.path.dirname(worktrees) orelse return null;
    const bare = !std.mem.eql(u8, std.fs.path.basename(common), ".git");
    const main = if (bare) common else std.fs.path.dirname(common) orelse return null;
    // The text comes from the repository. As `programPath` does: the prefix first, before the
    // system resolves anything.
    if (builtin.os.tag == .macos and std.mem.startsWith(u8, main, "/.resolve/")) return null;
    const real = std.Io.Dir.realPathFileAbsoluteAlloc(io, main, arena) catch |e| switch (e) {
        error.OutOfMemory, error.Canceled => |x| return x,
        else => main,
    };
    if (builtin.os.tag == .macos and std.mem.startsWith(u8, real, "/.resolve/")) return null;
    // `/` or a folder that holds the project would take every `PATH` entry under it away.
    if (below(real_root, real)) return null;
    // C1 R23: the entry names this worktree back.
    if (!try linksBack(arena, io, git_dir, dot_git)) return null;
    // C1 R23: and `<main>/.git` is the common folder itself.
    if (!bare) {
        const main_git = try std.fs.path.join(arena, &.{ real, ".git" });
        const st = std.Io.Dir.cwd().statFile(io, main_git, .{}) catch |e| switch (e) {
            error.Canceled => return error.Canceled,
            else => return null,
        };
        if (st.kind != .directory) return null;
        const a_real = try realOrNull(arena, io, main_git) orelse return null;
        const b_real = try realOrNull(arena, io, common) orelse return null;
        if (!std.mem.eql(u8, a_real, b_real)) return null;
    }
    return real;
}

/// C1 R23: the `gitdir` file in the entry `git_dir` is a regular file under 4 KiB that names
/// `dot_git`, compared by real path. git writes the path absolute, or, with
/// `worktree.useRelativePaths`, relative to the entry.
fn linksBack(arena: std.mem.Allocator, io: std.Io, git_dir: []const u8, dot_git: []const u8) error{ OutOfMemory, Canceled }!bool {
    const text = regular_file.readAlloc(io, try std.fs.path.join(arena, &.{ git_dir, "gitdir" }), arena, 4096) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Canceled => return error.Canceled,
        else => return false,
    };
    const named = parseGitFile(text, .gitdir) orelse return false;
    const abs = try std.fs.path.resolve(arena, &.{ git_dir, named });
    if (builtin.os.tag == .macos and std.mem.startsWith(u8, abs, "/.resolve/")) return false;
    const named_real = try realOrNull(arena, io, abs) orelse return false;
    const want = try realOrNull(arena, io, dot_git) orelse return false;
    return std.mem.eql(u8, named_real, want);
}

/// The real path of the absolute `path`; null when it cannot be resolved.
fn realOrNull(arena: std.mem.Allocator, io: std.Io, path: []const u8) error{ OutOfMemory, Canceled }!?[]const u8 {
    return std.Io.Dir.realPathFileAbsoluteAlloc(io, path, arena) catch |e| switch (e) {
        error.OutOfMemory, error.Canceled => |x| return x,
        else => null,
    };
}
```

- [ ] **Step 5: Check the size**

Run: `wc -l src/shared/paths.zig`
Expected: about 545 (well under 1,500).

- [ ] **Step 6: Run the R23 tests and the fuzz registry**

Run: `zig build test -Dtest-filter="C1 R23" --summary failures`
Expected: PASS.
Run: `zig build test -Dtest-filter="worktreeMain" --summary failures`
Expected: PASS (the M3a R14 refusals and the named-pipe test still give null).
Run: `python3 scripts/check-fuzz-registry.py`
Expected: exit 0, no output.
Run: `zig build fuzz -Dfuzz-target=worktree_gitdir --summary failures`
Expected: PASS (the seeds replay).

- [ ] **Step 7: Write the failing test for R24**

Append to `src/vcs/worktrees.zig` (an in-file test: `entryOf` is private):

```zig
test "C1 R24: entryOf prefers the entry whose gitdir names the folder byte for byte, whatever the order" {
    const testing = @import("testing.zig");
    const t = try testing.TestRepo.init(true);
    defer t.deinit();
    const a = t.arena.allocator();
    var g = t.git();
    var w = try Worktrees.open(a, &g, t.root);
    try t.sh(t.base, "ln -s repo alias && mkdir -p repo/.worktrees/x");
    const path = try t.path("repo/.worktrees/x");
    const by_bytes = try std.fmt.allocPrint(a, "{s}/.git\n", .{path});
    const by_real = try std.fmt.allocPrint(a, "{s}/.git\n", .{try t.path("alias/.worktrees/x")});
    // Each order of names, so one of the two runs meets the real-path match first in any readdir
    // order.
    for ([_][2][]const u8{ .{ by_real, by_bytes }, .{ by_bytes, by_real } }) |texts| {
        try t.sh(t.root, "rm -rf .git/worktrees && mkdir -p .git/worktrees/e1 .git/worktrees/e2");
        try t.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "repo/.git/worktrees/e1/gitdir", .data = texts[0] });
        try t.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "repo/.git/worktrees/e2/gitdir", .data = texts[1] });
        const want: []const u8 = if (texts[0].ptr == by_bytes.ptr) "e1" else "e2";
        try std.testing.expectEqualStrings(want, std.fs.path.basename((try w.entryOf(path)).?));
    }
}
```

- [ ] **Step 8: Run it to see it fail**

Run: `zig build test -Dtest-filter="C1 R24" --summary failures`
Expected: FAIL: `expected "e2", found "e1"` (or `expected "e1", found "e2"`, by the file system's readdir order): in one of the two orders the real-path match comes first.

- [ ] **Step 9: Write the implementation of R24**

In `src/vcs/worktrees.zig`, replace `entryOf` and its doc comment with:

```zig
    /// The folder `<common>/worktrees/<id>` whose `gitdir` file names `<path>/.git`: by the text,
    /// or, as git matches, by the real paths of both sides (links, and the case of a file system
    /// that ignores it). C1 R24: the first match by the text wins over any match by real path,
    /// whatever the order the folder lists them in.
    fn entryOf(w: *Worktrees, path: []const u8) Error!?[]const u8 {
        const a = w.arena;
        const io = w.git.io;
        const top = try std.fs.path.join(a, &.{ w.common, "worktrees" });
        const want = try std.fs.path.join(a, &.{ path, ".git" });
        const want_real = try w.realOf(path);
        var dir = std.Io.Dir.cwd().openDir(io, top, .{ .iterate = true }) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => return null,
        };
        defer dir.close(io);
        var it = dir.iterate();
        var seen: usize = 0;
        var by_real: ?[]const u8 = null;
        while (it.next(io) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => return null,
        }) |ent| {
            seen += 1;
            if (seen > max_entries) return null;
            if (ent.kind != .directory and ent.kind != .unknown) continue;
            const entry = try std.fs.path.join(a, &.{ top, ent.name });
            const text = try w.readSmall(try std.fs.path.join(a, &.{ entry, "gitdir" })) orelse continue;
            const named = std.mem.trimEnd(u8, text, "\r\n");
            if (std.mem.eql(u8, named, want)) return entry;
            if (by_real != null) continue;
            const real = want_real orelse continue;
            if (!std.mem.endsWith(u8, named, "/.git")) continue;
            const named_real = try w.realOf(named[0 .. named.len - "/.git".len]) orelse continue;
            if (std.mem.eql(u8, named_real, real)) by_real = entry;
        }
        return by_real;
    }
```

- [ ] **Step 10: Run the R24 test and the worktree tests**

Run: `zig build test -Dtest-filter="C1 R24" --summary failures`
Expected: PASS.
Run: `zig build test -Dtest-filter="M3b R32" --summary failures`
Expected: PASS (the real-path match through a link still finds the entry).

- [ ] **Step 11: Write the failing tests for R25**

Append to `src/vcs/repo_test.zig`:

```zig
fn expectArgv(want: []const []const u8, got: []const []const u8) !void {
    try std.testing.expectEqual(want.len, got.len);
    for (want, got) |w, g| try std.testing.expectEqualStrings(w, g);
}

test "C1 R25: every diff's argv has --end-of-options before the revisions and -- last" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try expectArgv(&.{ "diff", "--no-ext-diff", "--no-textconv", "--no-color", "--end-of-options", "-x..HEAD", "--" }, try repo.diffArgv(a, &.{}, false, &.{"-x..HEAD"}));
    try expectArgv(&.{ "diff", "--no-ext-diff", "--no-textconv", "--no-color", "--stat", "--end-of-options", "-x..HEAD", "--" }, try repo.diffArgv(a, &.{}, true, &.{"-x..HEAD"}));
    try expectArgv(&.{ "diff", "--no-ext-diff", "--no-textconv", "--no-color", "--cached", "--end-of-options", "-x", "--" }, try repo.diffArgv(a, &.{"--cached"}, false, &.{"-x"}));
    try expectArgv(&.{ "diff", "--no-ext-diff", "--no-textconv", "--no-color", "--cached", "--stat", "--end-of-options", "-x", "--" }, try repo.diffArgv(a, &.{"--cached"}, true, &.{"-x"}));
    try expectArgv(&.{ "diff", "--no-ext-diff", "--no-textconv", "--no-color", "--no-renames", "--src-prefix=a/", "--dst-prefix=b/", "-U0", "--end-of-options", "-x..abc", "--" }, try repo.redDiffArgv(a, "-x", "abc"));
}

test "C1 R25: a base that starts with - is a revision for diff, diffCached and redDiff, also past 1 MiB" {
    const t = try withIdentity();
    defer t.deinit();
    const a = t.arena.allocator();
    var g = t.git();
    try t.sh(t.root, "git update-ref refs/heads/-x HEAD");
    try t.sh(t.root, "echo small > s && git add s && " ++ testing.commit ++ " -m s");
    const red = (try repo.head(&g, a, t.root)).?;
    const plain = try repo.diff(&g, a, t.root, "-x", repo.max_diff_bytes);
    try std.testing.expect(has(plain.text, "+small"));
    try std.testing.expect(has((try repo.redDiff(&g, a, t.root, "-x", red)).?, "+small"));
    try t.sh(t.root, "echo staged > c && git add c");
    const staged = try repo.diffCached(&g, a, t.root, "-x", repo.max_diff_bytes);
    try std.testing.expect(has(staged.text, "+staged"));
    try std.testing.expect(has(staged.text, "+small"));
    // Over git's 1 MiB of stdout: the `--stat` fallback, with the same revisions.
    try t.sh(t.root, "awk 'BEGIN { for (i = 0; i < 30000; i++) printf \"line %06d of a file that makes the diff pass one mebibyte\\n\", i }' > huge && git add huge && " ++ testing.commit ++ " -m huge");
    const stat = try repo.diff(&g, a, t.root, "-x", repo.max_diff_bytes);
    try std.testing.expect(has(stat.text, "huge"));
    try std.testing.expectEqualStrings("the full diff is over 1 MiB, so this is `git diff --stat`", stat.note);
}

test "C1 R25: docs/workflows.md names git 2.24 as the floor" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    // Unit tests run in the build root.
    const text = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, "docs/workflows.md", arena.allocator(), .limited(1 << 20));
    try std.testing.expect(has(text, "git 2.24 or later"));
}
```

- [ ] **Step 12: Run them to see them fail**

Run: `zig build test -Dtest-filter="C1 R25" --summary failures`
Expected: FAIL to compile: `root source file struct 'repo' has no member named 'diffArgv'` (and `redDiffArgv`). (Once it compiles without the implementation, the git test fails with git's `unknown option` for `-x`, and the docs test fails.)

- [ ] **Step 13: Write the implementation of R25**

In `src/vcs/repo.zig`, replace everything from `const diff_flags = …` through the end of `redDiff` with:

```zig
const diff_flags = [_][]const u8{ "diff", "--no-ext-diff", "--no-textconv", "--no-color" };
const stat_flag = [_][]const u8{"--stat"};
/// C1 R25: after it, git reads every argument as a revision, never as an option. Git 2.24 or
/// later.
pub const end_of_options = "--end-of-options";

/// C1 R25: `git diff` with `diff_flags`, `opts` (`--cached`), `--stat` when `stat`, then
/// `--end-of-options`, `revs` and `--`: a revision that starts with `-` is never read as an
/// option or as a path.
pub fn diffArgv(a: std.mem.Allocator, opts: []const []const u8, stat: bool, revs: []const []const u8) error{OutOfMemory}![]const []const u8 {
    const stat_part: []const []const u8 = if (stat) &stat_flag else &.{};
    return std.mem.concat(a, []const u8, &.{ &diff_flags, opts, stat_part, &.{end_of_options}, revs, &.{"--"} });
}

/// R26: `git diff <base>..HEAD` in `dir`, cut to `cap` bytes at a character boundary with a
/// note; past `vcs.Git`'s 1 MiB, `git diff --stat` with a note.
pub fn diff(g: *Git, a: std.mem.Allocator, dir: []const u8, base: []const u8, cap: usize) Error!Diff {
    return diffOf(g, a, dir, &.{}, &.{try std.fmt.allocPrint(a, "{s}..HEAD", .{base})}, cap);
}

/// M4b-2 R8: `git diff --cached <base>` in `dir`: what is staged, from `base`; cut and noted as
/// `diff` is.
pub fn diffCached(g: *Git, a: std.mem.Allocator, dir: []const u8, base: []const u8, cap: usize) Error!Diff {
    return diffOf(g, a, dir, &.{"--cached"}, &.{base}, cap);
}

/// `git diff` with `diffArgv`'s order; the cut and the `--stat` fallback of R26.
fn diffOf(g: *Git, a: std.mem.Allocator, dir: []const u8, opts: []const []const u8, revs: []const []const u8, cap: usize) Error!Diff {
    const full = g.run(a, dir, try diffArgv(a, opts, false, revs), .read) catch |e| {
        if (e == error.Failed and tooLarge(g)) {
            const stat = try g.run(a, dir, try diffArgv(a, opts, true, revs), .read);
            return .{ .text = stat, .note = "the full diff is over 1 MiB, so this is `git diff --stat`" };
        }
        return e;
    };
    if (full.len <= cap) return .{ .text = full };
    var n = cap;
    while (n > 0 and full[n] & 0xC0 == 0x80) n -= 1;
    return .{ .text = full[0..n], .note = try std.fmt.allocPrint(a, "the diff is cut: {d} of its {d} bytes are left out", .{ full.len - n, full.len }) };
}

/// C1 R25: `redDiff`'s argv: `--end-of-options`, then `<base>..<red>`, then `--`.
pub fn redDiffArgv(a: std.mem.Allocator, base: []const u8, red: []const u8) error{OutOfMemory}![]const []const u8 {
    const span = try std.fmt.allocPrint(a, "{s}..{s}", .{ base, red });
    return a.dupe([]const u8, &.{ "diff", "--no-ext-diff", "--no-textconv", "--no-color", "--no-renames", "--src-prefix=a/", "--dst-prefix=b/", "-U0", end_of_options, span, "--" });
}

/// M4b-2 R9: the red commit's added lines for the test guard: `git diff -U0 <base>..<red>` with
/// fixed `a/` and `b/` prefixes (over a user's `diff.noprefix` or `diff.mnemonicPrefix`) and no
/// rename detection. Null when git wrote more than `vcs.Git`'s 1 MiB.
pub fn redDiff(g: *Git, a: std.mem.Allocator, dir: []const u8, base: []const u8, red: []const u8) Error!?[]const u8 {
    return g.run(a, dir, try redDiffArgv(a, base, red), .read) catch |e| {
        if (e == error.Failed and tooLarge(g)) return null;
        return e;
    };
}
```

In `docs/workflows.md`, under `## Before a run`, put this paragraph before the line `cx refuses, with exit code 2 and before it makes any worktree, when:`:

```markdown
cx needs git 2.24 or later (November 2019): it passes `--end-of-options` so that a revision that starts with `-` is never read as an option. With an older git, `git diff` fails with an unknown option.
```

- [ ] **Step 14: Check the sizes**

Run: `wc -l src/vcs/repo.zig src/vcs/repo_test.zig src/vcs/worktrees.zig`
Expected: about 190, 270 and 560.

- [ ] **Step 15: Run the R25 tests and the earlier diff tests**

Run: `zig build test -Dtest-filter="C1 R25" --summary failures`
Expected: PASS.
Run: `zig build test -Dtest-filter="M4b-1 R26" --summary failures`
Expected: PASS.
Run: `zig build test -Dtest-filter="M4b-2 R" --summary failures`
Expected: PASS (`diffCached` and `redDiff` give the same text as before).

- [ ] **Step 16: Run `task ci` and commit**

Run: `task ci`
Expected: exit 0.

```bash
git add src/shared/paths.zig src/fuzz_targets.zig tests/fuzz/targets.json tests/fuzz/corpus/worktree_gitdir docs/orchestration/specs/2026-12-11-cx-architecture-design.md src/vcs/worktrees.zig src/vcs/repo.zig src/vcs/repo_test.zig docs/workflows.md
git commit -m "fix(vcs): worktreeMain checks the link both ways, entryOf prefers a byte match, diffs pass --end-of-options; fuzz worktree_gitdir (C1 R23, R24, R25)

Claude-Session: https://claude.ai/code/session_013kg9L3isTJdk8x68gw6yuv"
```

---

### Task 14: ACP turn ids across processes, `session/load` of an unknown id, and the drain's cancel

**Implements:** R29, R30, R31

**Files:**
- Modify: `src/session/store.zig` — `Meta` (one field, `acp_turn`); new `Store.exists` next to `Store.open`
- Modify: `src/runtime/conversation.zig` — `Conversation.recorded_acp_turn`, `readModel`, new `Conversation.recordTurn` next to `recordChoice`; new free function `sessionExists` after `readMeta`; a test at the end
- Modify: `src/acp/sessions.zig` — `Sessions.load`; new private `Sessions.stored`; tests at the end
- Modify: `src/acp/dispatch.zig` — `Server.turn` (after the turn number is taken), `Server.drainLoop`, `Server.runJob` (now returns `bool`), new `Server.dropLine`; test helper `Live` (`initWith`, an allocator of its own), new helpers `waitRunning`, `stopOf`; tests at the end
- Test: `src/runtime/conversation.zig`, `src/acp/sessions.zig`, `src/acp/dispatch.zig`, `tests/e2e/acp.zig`

**Interfaces:**
- Consumes:
  - `session.Meta` (`src/session/store.zig`): `struct { id, project_root, created_ms: i64, updated_ms: i64, title, model, agent, parent, worktree, worktree_path, worktree_id, mode: []const u8 = "" }`; `Store.init(gpa, io, home) Store`; private `Store.sessionDir(self, gpa, project_root, id) ![]u8`, private `validId(id) bool`; `Session.writeMeta(self, meta: Meta) !void` (writes with `.whitespace = .indent_2`).
  - `runtime.conversation.readMeta(ar, io, sess: *session.Session) !?session.Meta`; `Conversation.recordChoice(self, model: ?[]const u8, mode: ?[]const u8) !void`; the test helper `TestHome` in `conversation.zig`.
  - `shared.paths.projectRoot(gpa, io, cwd_abs) ![]u8`, `shared.paths.cxHome(gpa, env) ![]u8` (errors `OutOfMemory`, `NoHome`).
  - `Sessions.fail(x, e, fmt, args) Error`, `Sessions.checkCwd`, `Sessions.makeRoom`, `Sessions.projectFor`, `Sessions.rememberedTurn`, `AcpSession.turn_no: u32`, `sessions.userTurns(history) u32`; test helper `Home` in `sessions.zig`.
  - `Server.turn(x, job: *Job) error{ OutOfMemory, Canceled }!Reply`, `Server.next(x) ?*Job`, `Job.create(gpa, s, id_json, blocks) error{OutOfMemory}!*Job`, `Job.destroy(j, gpa)`, `Reply = union(enum) { stop: wire.StopReason, failed: []const u8 }`, `wire.StopReason = enum { end_turn, max_turn_requests, refusal, cancelled }`, `wire.stopResult(a, reason) Error![]u8`, `server.Line(*Job).pop`, `Server.mutex`, `Server.active`, `Server.drain: ?std.Io.Future(void)`; test helper `Live` in `dispatch.zig`.
  - `std.Io.Future(void).cancel(f: *@This(), io: std.Io) void`; `std.Io.recancel(io)`.
  - `@import("mcp_test_options").fake_mcp_path` (relative to the build root; a script file with `{"mute":true}` makes the fake MCP server never answer).
  - e2e: `H.Project.init(script)`, `p.sessionDir() ![]u8`, `p.writeFile`, `p.env`; `Client.open`, `Client.newSession`, `Client.prompt`, `Client.response`, `Client.request`, `Client.updates`, `Client.finish`, `stopReason` in `tests/e2e/acp.zig`.
- Produces:
  - `session.Meta.acp_turn: u64 = 0`;
  - `session.Store.exists(self: *Store, project_root: []const u8, id: []const u8) error{ OutOfMemory, Canceled }!bool`;
  - `runtime.Conversation.recorded_acp_turn: u64 = 0`; `Conversation.recordTurn(self: *Conversation, n: u64) !void`;
  - `runtime.conversation.sessionExists(gpa, io, home: []const u8, project_root: []const u8, id: []const u8) error{ OutOfMemory, Canceled }!bool`.

- [ ] **Step 1: Write the failing unit tests for R29 and R30**

Append to `src/runtime/conversation.zig`:

```zig
test "C1 R29: recordTurn writes acp_turn into the meta, and a reopened conversation reads it back" {
    var t: TestHome = undefined;
    try t.init();
    defer t.deinit();
    var d: Diag = .{};
    const c = try Conversation.start(&t.store, "/p", .{ .new = "fake/m" }, &d);
    try c.recordTurn(4);
    try std.testing.expectEqual(@as(u64, 4), c.recorded_acp_turn);
    // `updateMeta` reads the meta first, so it keeps the number.
    try c.updateMeta("fake/m", "build", null, "first prompt");
    const id = try std.testing.allocator.dupe(u8, c.sess.id);
    defer std.testing.allocator.free(id);
    c.close();
    const r = try Conversation.start(&t.store, "/p", .{ .id = id }, &d);
    defer r.close();
    try std.testing.expectEqual(@as(u64, 4), r.recorded_acp_turn);
    try std.testing.expect(try sessionExists(std.testing.allocator, std.testing.io, t.home, "/p", id));
    try std.testing.expect(!try sessionExists(std.testing.allocator, std.testing.io, t.home, "/p", "ffffffffffffffffffff"));
    try std.testing.expect(!try sessionExists(std.testing.allocator, std.testing.io, t.home, "/other", id));
    try std.testing.expect(!try sessionExists(std.testing.allocator, std.testing.io, t.home, "/p", "../x"));
}
```

Append to `src/acp/sessions.zig`:

```zig
test "C1 R29: load goes on from the meta's acp_turn when it is greater than the count and the remembered number" {
    var h: Home = undefined;
    try h.init("{\"model\":\"fake/m\"}", .{});
    defer h.deinit();
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const p0 = try h.dir(a, "p0");
    const s = try h.s.create(p0);
    const id = try a.dupe(u8, s.id());
    // As another process left it: 7 turns taken, none of them in this process's memory.
    try s.conv.recordTurn(7);
    h.s.close(s);
    try T.expectEqual(@as(u32, 0), h.s.rememberedTurn(id));
    try T.expectEqual(@as(u32, 7), (try h.s.load(id, p0)).turn_no);
}

test "C1 R30: loading an id this project does not have closes no session and starts no runtime" {
    var h: Home = undefined;
    try h.init("{\"model\":\"fake/m\"}", .{});
    defer h.deinit();
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const p0 = try h.dir(a, "p0");
    var ids: [max_sessions][]const u8 = undefined;
    for (&ids) |*id| id.* = try a.dupe(u8, (try h.s.create(p0)).id());
    // A valid id, in another project: p1 has no runtime yet.
    try T.expectError(error.NotFound, h.s.load("ffffffffffffffffffff", try h.dir(a, "p1")));
    try T.expectEqualStrings("session not found", h.s.why);
    // And in p0, whose runtime is open: still no session closes.
    try T.expectError(error.NotFound, h.s.load("ffffffffffffffffffff", p0));
    try T.expectEqual(@as(usize, max_sessions), h.s.open.items.len);
    for (ids) |id| try T.expect(h.s.find(id) != null);
    var open: usize = 0;
    for (h.s.projects) |p| open += @intFromBool(p != null);
    try T.expectEqual(@as(usize, 1), open);
}
```

- [ ] **Step 2: Run them to see them fail**

Run: `zig build test -Dtest-filter="C1 R29" --summary failures`
Expected: FAIL to compile: `no field or member function named 'recordTurn' in 'runtime.conversation.Conversation'` (and `recorded_acp_turn`, `sessionExists`).
Run: `zig build test -Dtest-filter="C1 R30" --summary failures`
Expected: FAIL to compile for the same reason (the file is one test binary).

- [ ] **Step 3: Write the store and conversation parts**

In `src/session/store.zig`, in `pub const Meta = struct { … }`, change the end of the line from `mode: []const u8 = "" };` to:

```zig
mode: []const u8 = "", acp_turn: u64 = 0 };
```

and put this doc line right above `pub const Meta`:

```zig
/// `acp_turn` (C1 R29): the last turn number `cx acp` took in the session, so ids never repeat
/// across processes; 0 for a session `cx acp` never ran.
```

In `src/session/store.zig`, after `Store.open`, add:

```zig
    /// C1 R30: whether the session `id` of the project has a folder; false for an id that is not
    /// valid. Opens nothing and takes no lock.
    pub fn exists(self: *Store, project_root: []const u8, id: []const u8) error{ OutOfMemory, Canceled }!bool {
        if (!validId(id)) return false;
        const dir_path = try self.sessionDir(self.gpa, project_root, id);
        defer self.gpa.free(dir_path);
        std.Io.Dir.cwd().access(self.io, dir_path, .{}) catch |e| switch (e) {
            error.Canceled => return error.Canceled,
            error.FileNotFound => return false,
            // `open` says what is wrong.
            else => return true,
        };
        return true;
    }
```

In `src/runtime/conversation.zig`, after the field `recorded_mode`, add:

```zig
    /// C1 R29: the last turn number `cx acp` took in this session, from the meta data; 0 when
    /// unknown.
    recorded_acp_turn: u64 = 0,
```

In `readModel`, after `self.recorded_mode = m.mode;`, add:

```zig
            self.recorded_acp_turn = m.acp_turn;
```

After `recordChoice`, add:

```zig
    /// C1 R29: `cx acp`'s turn number `n`, in the meta data now, with `recordChoice`'s
    /// read-modify-write. Without a meta there is nothing to change.
    pub fn recordTurn(self: *Conversation, n: u64) !void {
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        var meta = try readMeta(arena.allocator(), self.io, self.sess) orelse return;
        meta.acp_turn = n;
        try self.sess.writeMeta(meta);
        self.recorded_acp_turn = n;
    }
```

After `pub fn readMeta(…)`, add:

```zig
/// C1 R30: whether `id` is a stored session of `project_root` among the sessions of `home`
/// (`~/.cx`), without opening it or starting a runtime.
pub fn sessionExists(gpa: std.mem.Allocator, io: std.Io, home: []const u8, project_root: []const u8, id: []const u8) error{ OutOfMemory, Canceled }!bool {
    var store = session.Store.init(gpa, io, home);
    return store.exists(project_root, id);
}
```

- [ ] **Step 4: Write the `Sessions.load` part**

In `src/acp/sessions.zig`, in `Sessions.load`, right after `defer x.o.gpa.free(cwd);`, add:

```zig
        // C1 R30: an id the project does not have closes no session and starts no runtime.
        if (!try x.stored(cwd, id)) return x.fail(error.NotFound, "session not found", .{});
```

and replace

```zig
        // R6: a reopened session's numbers go on from its last turn, never back.
        s.turn_no = @max(s.turn_no, last_turn);
```

with

```zig
        // R6: a reopened session's numbers go on from its last turn, never back. C1 R29: nor
        // from the last one another process took (the meta's `acp_turn`).
        const stored_turn: u32 = @intCast(@min(conv.recorded_acp_turn, std.math.maxInt(u32)));
        s.turn_no = @max(s.turn_no, last_turn, stored_turn);
```

After `Sessions.load`, add:

```zig
    /// C1 R30: whether `cwd`'s project has the stored session `id`, found as `projectFor` and
    /// the runtime's store find it, without starting either.
    fn stored(x: *Sessions, cwd: []const u8, id: []const u8) Error!bool {
        const gpa = x.o.gpa;
        const root = shared.paths.projectRoot(gpa, x.o.io, cwd) catch return error.OutOfMemory;
        defer gpa.free(root);
        const home = shared.paths.cxHome(gpa, x.o.env) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            // The runtime fails to start and says why.
            error.NoHome => return true,
        };
        defer gpa.free(home);
        return runtime.conversation.sessionExists(gpa, x.o.io, home, root, id);
    }
```

(`projectFor` maps `projectRoot`'s errors to `OutOfMemory` the same way.)

- [ ] **Step 5: Run the unit tests for R29 and R30**

Run: `zig build test -Dtest-filter="C1 R29" --summary failures`
Expected: PASS (the `sessions.zig` and `conversation.zig` tests).
Run: `zig build test -Dtest-filter="C1 R30" --summary failures`
Expected: PASS.
Run: `zig build test -Dtest-filter="M3c R" --summary failures`
Expected: PASS (`M3c R4`'s unknown ids are still `NotFound`; `M3c R13`'s reopen still works).

- [ ] **Step 6: Write the failing dispatch tests for R29 and R31**

In `src/acp/dispatch.zig`, replace the whole `Live` struct's fields, `init` and `deinit` with (the other methods stay):

```zig
/// A server over a temporary home and a project `p` (a git root), fed lines by hand.
const Live = struct {
    gpa: std.mem.Allocator,
    tmp: std.testing.TmpDir,
    base: [:0]u8,
    env: std.process.Environ.Map,
    out: std.Io.Writer.Allocating,
    err: std.Io.Writer.Allocating,
    x: *Server,

    fn init(l: *Live) !void {
        return l.initWith("{\"model\":\"fake/m\",\"provider\":{\"fake\":{\"models\":[\"m\",\"n\"]}}}", T.allocator);
    }

    /// `user_config` is `~/.cx/config.jsonc`, with `BASE` replaced by the temp folder. `gpa`
    /// is the server's: a test that cancels the drain task passes `std.heap.smp_allocator`,
    /// as the testing allocator can swallow a cancel (it takes a lock).
    fn initWith(l: *Live, user_config: []const u8, gpa: std.mem.Allocator) !void {
        l.gpa = gpa;
        l.tmp = std.testing.tmpDir(.{});
        try l.tmp.dir.createDirPath(T.io, "home/.cx");
        try l.tmp.dir.createDirPath(T.io, "p/.git");
        l.base = try l.tmp.dir.realPathFileAlloc(T.io, ".", gpa);
        const config_text = try std.mem.replaceOwned(u8, gpa, user_config, "BASE", l.base);
        defer gpa.free(config_text);
        try l.tmp.dir.writeFile(T.io, .{ .sub_path = "home/.cx/config.jsonc", .data = config_text });
        l.env = .init(gpa);
        var buf: [4096]u8 = undefined;
        try l.env.put("HOME", try std.fmt.bufPrint(&buf, "{s}/home", .{l.base}));
        try l.env.put("CX_HOME", try std.fmt.bufPrint(&buf, "{s}/home/.cx", .{l.base}));
        try l.env.put("CX_NO_KEYCHAIN", "1");
        try l.env.put("PATH", "/usr/bin:/bin");
        l.out = .init(gpa);
        l.err = .init(gpa);
        l.x = try gpa.create(Server);
        l.x.init(gpa, T.io, &l.env, &l.out.writer, &l.err.writer, .{ .version = "1" });
        try l.x.handleLine("{\"jsonrpc\":\"2.0\",\"id\":1,\"method\":\"initialize\",\"params\":{\"protocolVersion\":1}}");
    }
    fn deinit(l: *Live) void {
        l.x.deinit();
        l.gpa.destroy(l.x);
        l.out.deinit();
        l.err.deinit();
        l.env.deinit();
        l.gpa.free(l.base);
        l.tmp.cleanup();
    }
```

Append to the end of `src/acp/dispatch.zig`:

```zig
/// Waits until `s`'s prompt has left the line and its turn runs.
fn waitRunning(l: *Live, s: *sessions.AcpSession) !void {
    for (0..1000) |_| {
        {
            l.x.mutex.lockUncancelable(T.io);
            defer l.x.mutex.unlock(T.io);
            if (s.state == .running) return;
        }
        try T.io.sleep(.fromMilliseconds(10), .awake);
    }
    return error.Timeout;
}

/// The `stopReason` of the reply to request `id` in `written`; null without one.
fn stopOf(a: std.mem.Allocator, written: []const u8, id: i64) !?[]const u8 {
    var lines = std.mem.splitScalar(u8, written, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        const m = (try std.json.parseFromSliceLeaky(std.json.Value, a, line, .{})).object;
        if (m.get("method") != null) continue;
        const got = m.get("id") orelse continue;
        if (got != .integer or got.integer != id) continue;
        const result = m.get("result") orelse return null;
        return result.object.get("stopReason").?.string;
    }
    return null;
}

test "C1 R29: a blocked prompt and a prompt cancelled while servers start each advance acp_turn in the meta" {
    var l: Live = undefined;
    try l.initWith("{\"model\":\"fake/m\",\"hooks\":{\"UserPromptSubmit\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"exit 2\"}]}]}}", T.allocator);
    defer l.deinit();
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const s = try l.open();
    // A UserPromptSubmit hook blocks it: no message reaches the history.
    const blocked = try Job.create(T.allocator, s, "9", &.{.{ .text = "hi" }});
    defer blocked.destroy(T.allocator);
    try T.expectEqual(wire.StopReason.refusal, (try l.x.turn(blocked)).stop);
    try T.expectEqual(@as(u64, 1), (try runtime.conversation.readMeta(a, T.io, s.conv.sess)).?.acp_turn);
    // Cancelled while the servers start: a fresh session, whose tool set is not fixed yet
    // (`conv.mcp == null`), so `prepareToolsFor` reaches `Manager.waitStarting`, which sees the
    // flag and gives `error.Cancelled` before anything is sent. (On `s` the set is fixed after
    // its first turn and `prepareToolsFor` returns at once, never looking at the flag.)
    const s2 = try l.open();
    try T.expect(s2.conv.mcp == null);
    s2.cancel.store(true, .release);
    const cancelled = try Job.create(T.allocator, s2, "10", &.{.{ .text = "hi" }});
    defer cancelled.destroy(T.allocator);
    try T.expectEqual(wire.StopReason.cancelled, (try l.x.turn(cancelled)).stop);
    try T.expectEqual(@as(u64, 1), (try runtime.conversation.readMeta(a, T.io, s2.conv.sess)).?.acp_turn);
    try T.expectEqual(@as(u64, 1), s2.conv.recorded_acp_turn);
    // No user message: the turn ended in `prepare`, before `runTurn`.
    try T.expectEqual(@as(u32, 0), sessions.userTurns(s2.conv.history.items));
    // The first session's number is its own.
    try T.expectEqual(@as(u64, 1), (try runtime.conversation.readMeta(a, T.io, s.conv.sess)).?.acp_turn);
}

test "C1 R31: a cancel of the drain task answers the running prompt and those in line cancelled, and the drain stops" {
    const gpa = std.heap.smp_allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const fake = try std.Io.Dir.cwd().realPathFileAlloc(T.io, @import("mcp_test_options").fake_mcp_path, a);
    // A user MCP server that never answers: each turn waits for it in `prepare`, where a
    // cancel of the task is `error.Canceled`.
    var l: Live = undefined;
    try l.initWith(try std.fmt.allocPrint(a, "{{\"model\":\"fake/m\",\"mcp\":{{\"slow\":{{\"type\":\"local\",\"command\":[{f},\"BASE/mute.json\"],\"timeout_ms\":20000}}}}}}", .{std.json.fmt(fake, .{})}), gpa);
    defer l.deinit();
    try l.tmp.dir.writeFile(T.io, .{ .sub_path = "mute.json", .data = "{\"mute\":true}" });
    const s1 = try l.open();
    const s2 = try l.open();
    const s3 = try l.open();
    const start = std.Io.Timestamp.now(T.io, .awake).toMilliseconds();
    for ([_]*sessions.AcpSession{ s1, s2, s3 }, [_]i64{ 11, 12, 13 }) |s, id|
        try l.send("{{\"jsonrpc\":\"2.0\",\"id\":{d},\"method\":\"session/prompt\",\"params\":{{\"sessionId\":\"{s}\",\"prompt\":[{{\"type\":\"text\",\"text\":\"hi\"}}]}}}}", .{ id, s.id() });
    try waitRunning(&l, s1);
    // The reader is this test: nobody else touches `drain`.
    if (l.x.drain) |*f| f.cancel(T.io);
    l.x.drain = null;
    // Long before the server's 20 s start limit: nothing waited for it after the cancel.
    try T.expect(std.Io.Timestamp.now(T.io, .awake).toMilliseconds() - start < 10_000);
    for ([_]i64{ 11, 12, 13 }) |id| {
        errdefer std.debug.print("reply {d}\n{s}\n", .{ id, l.out.written() });
        try T.expectEqualStrings("cancelled", (try stopOf(a, l.out.written(), id)) orelse "no stop reply");
    }
    try T.expect(!l.x.active);
    try T.expect(l.x.line.pop() == null);
    for ([_]*sessions.AcpSession{ s1, s2, s3 }) |s| try T.expectEqual(sessions.State.idle, s.state);
    // The prompts in line never ran a turn: the cancel stayed pending and the loop stopped.
    try T.expectEqual(@as(u32, 0), s2.turn_no);
    try T.expectEqual(@as(u32, 0), s3.turn_no);
}
```

- [ ] **Step 7: Run them to see them fail**

Run: `zig build test -Dtest-filter="C1 R29: a blocked" --summary failures`
Expected: FAIL: `expected 1, found 0` (`acp_turn` is never written).
Run: `zig build test -Dtest-filter="C1 R31" --summary failures`
Expected: FAIL after about 20 s, at the `< 10_000` check: without the recancel the drain loop goes on to `s2`'s prompt, whose turn waits out the server's start limit (and then fails, so reply 12 is `no stop reply`).

- [ ] **Step 8: Write the dispatch part**

In `src/acp/dispatch.zig`, in `Server.turn`, right after the `const turn_no = blk: { … };` block, add:

```zig
        // C1 R29: the number goes into the meta before the turn runs, so a later process goes
        // on from it; blocked, `/compact`, cancelled and failed turns count too. After the
        // unlock: the write syncs.
        s.conv.recordTurn(turn_no) catch |e| switch (e) {
            error.Canceled => return error.Canceled,
            else => {
                var buf: [128]u8 = undefined;
                x.diag.warning(x.gpa, std.fmt.bufPrint(&buf, "could not update the session meta: {t}", .{e}) catch "could not update the session meta");
            },
        };
```

Replace `drainLoop` and `runJob` with:

```zig
    /// R14: runs the prompts in line, one at a time, then ends. C1 R31: when the task is
    /// cancelled, it ends after the running prompt, and the prompts still in line end
    /// `cancelled`.
    fn drainLoop(x: *Server) void {
        while (x.next()) |job| if (!x.runJob(job)) {
            // The line's answers first, then the recancel: with the cancel pending again, a
            // write to a real stdout (a `File.Writer` on `Io.Threaded`) would fail with
            // `error.Canceled`, `Out` would mark itself failed and every later answer would be
            // lost.
            x.dropLine();
            x.io.recancel();
            return;
        };
    }

    /// C1 R31: answers every prompt still in line `cancelled`, and leaves the line, so a later
    /// prompt starts a new drain task.
    fn dropLine(x: *Server) void {
        x.mutex.lockUncancelable(x.io);
        defer x.mutex.unlock(x.io);
        while (x.line.pop()) |job| {
            job.session.state = .idle;
            const a = job.arena.allocator();
            x.out.result(a, job.id_json, wire.stopResult(a, .cancelled) catch "{\"stopReason\":\"cancelled\"}") catch {};
            job.destroy(x.gpa);
        }
        x.active = false;
    }

    /// Runs `job`'s turn and answers it. False when the task was cancelled (C1 R31): the
    /// prompt is answered `cancelled`; the caller answers the line, then recancels.
    fn runJob(x: *Server, job: *Job) bool {
        defer job.destroy(x.gpa);
        const a = job.arena.allocator();
        var canceled = false;
        const reply: Reply = x.turn(job) catch |e| switch (e) {
            error.OutOfMemory => .{ .failed = "out of memory" },
            error.Canceled => r: {
                canceled = true;
                break :r .{ .stop = .cancelled };
            },
        };
        {
            x.mutex.lockUncancelable(x.io);
            defer x.mutex.unlock(x.io);
            job.session.state = .idle;
            x.current = null;
            x.current_cancel.store(null, .release);
        }
        // After idle: a client that prompts again on this answer is never refused as busy.
        switch (reply) {
            .stop => |why| x.out.result(a, job.id_json, wire.stopResult(a, why) catch return x.noMemory(canceled, job)) catch x.out.failureNoMemory(job.id_json),
            .failed => |text| x.out.failure(a, job.id_json, jsonrpc.internal_error, text) catch x.out.failureNoMemory(job.id_json),
        }
        // No recancel here: `drainLoop` answers the line first, then recancels.
        return !canceled;
    }

    /// `runJob`'s answer could not be made: out of memory, said with the request's id.
    fn noMemory(x: *Server, canceled: bool, job: *Job) bool {
        x.out.failureNoMemory(job.id_json);
        return !canceled;
    }
```

(`runJob`'s old `catch return x.out.failureNoMemory(job.id_json)` returned `void`; now that it returns `bool`, `noMemory` keeps the same answer and passes the cancel on to `drainLoop`. The order in `drainLoop` matters: `std.Io.Writer.Allocating`, which the tests use, never checks the cancel, so the tests alone would not catch a recancel before `dropLine`.)

- [ ] **Step 9: Check the sizes**

Run: `wc -l src/acp/dispatch.zig src/acp/sessions.zig src/runtime/conversation.zig src/session/store.zig`
Expected: about 1,040, 850, 715 and 960; all under 1,500.

- [ ] **Step 10: Run the dispatch tests**

Run: `zig build test -Dtest-filter="C1 R29" --summary failures`
Expected: PASS.
Run: `zig build test -Dtest-filter="C1 R31" --summary failures`
Expected: PASS, in a few seconds.
Run: `zig build test -Dtest-filter="M3c R" --summary failures`
Expected: PASS (the `Live` tests on the default config).

- [ ] **Step 11: Write the failing e2e test for R29 across processes**

Append to `tests/e2e/acp.zig`:

```zig
test "C1 R29: turn ids go on in a new process after /compact lowered the count; meta.json keeps acp_turn" {
    const p = try H.Project.init(
        "{\"text\":\"a\"}\n{\"text\":\"b\"}\n{\"text\":\"c\"}\n{\"text\":\"S\"}\n" ++
            "{\"tool_calls\":[{\"name\":\"read\",\"args\":{\"path\":\"a.txt\"}}]}\n{\"text\":\"read it\"}\n",
    );
    defer p.deinit();
    try p.env.put("CX_CONFIG_CONTENT", "{\"model\":\"fake/m\",\"compaction\":{\"auto\":false}}");
    try p.writeFile("a.txt", "alpha\n");
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const sid = sid: {
        const c = try Client.open(p, &.{});
        defer c.deinit();
        const sid = try a.dupe(u8, try c.newSession(null));
        // Turns 1 to 3, then turn 4: `/compact` leaves fewer user messages than turns.
        for ([_][]const u8{ "one", "two", "three" }) |t| try T.expectEqualStrings("end_turn", stopReason(try c.response(try c.prompt(sid, t))));
        try T.expectEqualStrings("end_turn", stopReason(try c.response(try c.prompt(sid, "/compact"))));
        try T.expectEqual(@as(u8, 0), try c.finish());
        break :sid sid;
    };
    const c = try Client.open(p, &.{});
    defer c.deinit();
    _ = try c.response(try c.request("session/load", try std.fmt.allocPrint(a, "{{\"sessionId\":\"{s}\",\"cwd\":\"{s}\",\"mcpServers\":[]}}", .{ sid, p.repo })));
    try T.expectEqualStrings("end_turn", stopReason(try c.response(try c.prompt(sid, "read a.txt"))));
    const card = (try c.updates(a, "tool_call"))[0];
    errdefer std.debug.print("toolCallId {s}\n", .{card.get("toolCallId").?.string});
    try T.expect(std.mem.startsWith(u8, card.get("toolCallId").?.string, "5-"));
    const meta_text = try std.Io.Dir.cwd().readFileAlloc(p.io, try std.fs.path.join(a, &.{ try p.sessionDir(), "meta.json" }), a, .limited(1 << 20));
    const meta = (try std.json.parseFromSliceLeaky(std.json.Value, a, meta_text, .{})).object;
    try T.expectEqual(@as(i64, 5), meta.get("acp_turn").?.integer);
}
```

- [ ] **Step 12: Run the e2e test**

Before Step 3's changes this test fails with `toolCallId 2-…` (or another number below 5): the new process counted only the user messages left after `/compact`. With Steps 3–8 in place:

Run: `zig build && CX_BIN=$PWD/zig-out/bin/cx zig build e2e --summary failures`
Expected: PASS, including "C1 R29: turn ids go on in a new process …".

(To see it fail first, run the same command with Step 8's `recordTurn` call commented out: FAIL at the `startsWith(…, "5-")` check, with `toolCallId 2-…` printed. Put the call back.)

- [ ] **Step 13: Run `task ci` and commit**

Run: `task ci`
Expected: exit 0.

```bash
git add src/session/store.zig src/runtime/conversation.zig src/acp/sessions.zig src/acp/dispatch.zig tests/e2e/acp.zig
git commit -m "fix(acp): turn ids go on across processes (acp_turn in meta), load of an unknown id evicts nothing, a cancelled drain recancels and answers the line (C1 R29, R30, R31)

Claude-Session: https://claude.ai/code/session_013kg9L3isTJdk8x68gw6yuv"
```

---

### Task 15: LSP: no send after a late eviction, and the manager's leak

**Implements:** R32, R33

**Files:**
- Modify: `src/lsp/client.zig`: new `builtin` import; `Client` (new field `on_evicted`, called under `builtin.is_test`), `Client.give` (after the eviction's `didClose`, and the `didOpen`/`didChange` send's error switch), `Client.SendError` (new `Late`), `Client.sendLocked` (refuses a passed deadline), `Client.start` (the `initialize` send's switch), file-level `lost`
- Modify: `src/lsp/manager.zig`: `Manager` (new field `leaks`, new `leaked`), `Manager.shutdown` (end), `Manager.orphanLocked`
- Modify: `src/runtime/runtime.zig`: new `Runtime.leaked` (after `shutdownServers`)
- Modify: `src/ui/run.zig`: the leave path that reads `rt.mcp.leaked()` (about line 950, in the function that calls `rt.shutdownServers()` and `ui.endProcess()`)
- Modify: `src/cli/ask_cmd.zig`: new `builtin` import; `Ctx` (doc of `mcp_leaked`, new field `started`), `execute` (`defer if (!rt.leaked()) rt.deinit();`, calls `started` under `builtin.is_test`; the shutdown `defer` sets the flag from `rt.leaked()`)
- Modify: `src/cli/workflow_cmd.zig`: `Ctx.mcp_leaked` doc; `runArgs` (`defer if (!rt.leaked()) rt.deinit();`; the shutdown `defer` sets the flag from `rt.leaked()`)
- Modify: `src/acp/sessions.zig`: `Project.close`
- Test: `src/lsp/client_test.zig`, `src/lsp/manager_test.zig`, `src/runtime/runtime.zig` (tests at the end), `src/cli/ask_test.zig`, `src/acp/sessions.zig` (tests at the end)

**Interfaces:**
- Consumes:
  - `lsp.Client.give(c: *Client, a: std.mem.Allocator, path: []const u8, text: []const u8, language_id: []const u8, deadline: i64) error{ OutOfMemory, Canceled }!?docs.Sent`; `Client.sendLocked(c, body, deadline) SendError!void`; `Client.stateNow`, `Client.destroy`; `c.book.close(path) bool` (under `c.mutex`); `docs.Sent{ version: i64, after: u64 }`; `docs.max_open = 256`.
  - `lsp.Manager.shutdown(m: *Manager) void`, `Manager.setTrusted(m, yes: bool) void`, `Manager.letGo(m, id: u32) void`, `manager.release_wait_ms = 1_500`, `Manager.orphans: [max_orphans]?Orphan`, `Orphan = struct { id: u32, client: *Client, refs: u32 }`.
  - `mcp.Manager.leaked(m: *const Manager) bool`, `mcp.Manager.leaks: std.atomic.Value(bool)`.
  - `runtime.Runtime.initWith(gpa, io, env, cwd_abs, warn) !*Runtime`, `Runtime.shutdownServers(self: *Runtime) void`.
  - `skills.find(gpa, io, home, root) error{ OutOfMemory, Canceled }!skills.Set`.
  - Test helpers: `client_test.zig`'s `Run`, `waitState`, `str`; `manager_test.zig`'s `Run`, `hold`, `places`, `Held`; `rig.nowMs`, `rig.Place.received`, `rig.Place.waitLog`; `runtime.zig`'s `McpRig`; `ask_test.zig`'s `Harness`, `text_script`; `sessions.zig`'s `Home`.
- Produces:
  - `lsp.Client.on_evicted: ?*const fn (*Client) void = null` (tests only);
  - `lsp.Manager.leaks: std.atomic.Value(bool)`, `lsp.Manager.leaked(m: *const Manager) bool`;
  - `runtime.Runtime.leaked(self: *const Runtime) bool`: `mcp.leaked() or lsp.leaked()`;
  - `ask_cmd.Ctx.started: ?*const fn (*runtime.Runtime) void = null` (tests only).

- [ ] **Step 1: Write the failing R32 test**

Append to `src/lsp/client_test.zig`:

```zig
/// C1 R32: stands in for an eviction `didClose` that takes longer than the give's deadline.
fn sleepPastDeadline(c: *Client) void {
    _ = c;
    io.sleep(.fromMilliseconds(150), .awake) catch {};
}

test "C1 R32: a deadline that passes during the eviction's didClose sends nothing more, forgets the file and leaves the server ready" {
    const r = try Run.init();
    defer r.deinit();
    const a = r.p.arena.allocator();
    const c = try r.start("{\"log\":\"LOG\",\"quiet\":true}", "root", 5000);
    try testing.expectEqual(client.State.ready, try waitState(c, 5000));
    const far = rig.nowMs() + 10_000;
    for (0..256) |i| _ = (try c.give(a, try r.p.path(try std.fmt.allocPrint(a, "root/f{d}.zig", .{i})), "x", "zig", far)).?;
    // The 257th file evicts f0; the deadline passes while its `didClose` is under way.
    c.on_evicted = sleepPastDeadline;
    const new = try r.p.path("root/new.zig");
    try testing.expectEqual(@as(?@import("docs.zig").Sent, null), try c.give(a, new, "z", "zig", rig.nowMs() + 100));
    c.on_evicted = null;
    _ = try r.p.waitLog("didClose", 3000);
    // A few of the watch's 50 ms rounds: nothing it could end.
    try io.sleep(.fromMilliseconds(200), .awake);
    try testing.expectEqual(client.State.ready, c.stateNow());
    try testing.expectEqual(@as(usize, 0), r.got.count());
    try testing.expectEqual(@as(usize, 256), (try r.p.received("textDocument/didOpen")).len);
    const closed = try r.p.received("textDocument/didClose");
    try testing.expectEqual(@as(usize, 1), closed.len);
    try testing.expect(std.mem.endsWith(u8, str(closed[0], &.{ "params", "textDocument", "uri" }), "/root/f0.zig"));
    // The book no longer has new.zig: the next give opens it (version 1), with room to spare.
    const again = (try c.give(a, new, "z", "zig", rig.nowMs() + 3000)).?;
    try testing.expectEqual(@as(i64, 1), again.version);
    _ = try r.p.waitLog("new.zig", 3000);
    try testing.expectEqual(@as(usize, 257), (try r.p.received("textDocument/didOpen")).len);
}
```

- [ ] **Step 2: Run the test to see it fail**

Run: `zig build test -Dtest-filter="C1 R32" --summary failures`
Expected: FAIL to compile: `no field named 'on_evicted' in struct 'client.Client'`.

- [ ] **Step 3: Write the R32 implementation**

In `src/lsp/client.zig`, after `const std = @import("std");` add `const builtin = @import("builtin");` (the file has no such import yet), and in `Client`, after the field `leaked: bool = false,` add:

```zig
    /// Tests only (C1 R32): runs in `give` right after the `didClose` that makes room.
    on_evicted: ?*const fn (*Client) void = null,
```

In `Client.start`, replace the `initialize` send's switch:

```zig
        c.send(try initializeBody(arena.allocator(), c), c.init_deadline) catch |e| switch (e) {
            error.Canceled => return error.Canceled,
            error.OutOfMemory, error.TooLarge, error.Closed, error.Late => {},
        };
```

In `Client.give`, extend the doc comment's last sentence and replace the body from the `didClose` line through the `didOpen`/`didChange` send (the `if (g.closed) |old| ...` line up to and including the `c.sendLocked(body, deadline) catch |e| switch (e) { ... };` block) with:

```zig
        if (g.closed) |old| {
            c.sendLocked(try docBody(a, "textDocument/didClose", .{ .textDocument = .{ .uri = try frame.fileUri(a, old) } }), deadline) catch |e| return lost(e);
            if (builtin.is_test) if (c.on_evicted) |f| f(c);
            // C1 R32: the deadline passed during the eviction: nothing more is sent, and the
            // book forgets `path`, which it took in `give` above, so the next give opens it.
            if (nowMs(c.io) >= deadline) {
                c.mutex.lockUncancelable(c.io);
                _ = c.book.close(path);
                c.mutex.unlock(c.io);
                return null;
            }
        }
        const body = if (g.opened)
            try docBody(a, "textDocument/didOpen", .{ .textDocument = .{ .uri = uri, .languageId = language_id, .version = g.version, .text = text } })
        else
            try docBody(a, "textDocument/didChange", .{ .textDocument = .{ .uri = uri, .version = g.version }, .contentChanges = &[_]struct { text: []const u8 }{.{ .text = text }} });
        c.sendLocked(body, deadline) catch |e| switch (e) {
            error.TooLarge => {
                // Forgotten: the server keeps the text it had (it was open unless `opened`).
                c.mutex.lockUncancelable(c.io);
                _ = c.book.close(path);
                c.mutex.unlock(c.io);
                if (!g.opened) c.sendLocked(try docBody(a, "textDocument/didClose", .{ .textDocument = .{ .uri = uri } }), deadline) catch |e2| return lost(e2);
                return null;
            },
            // C1 R32: too late, nothing went: a file only now opened is forgotten, so that the
            // next give opens it; a changed one keeps its newer version, which only grows.
            error.Late => {
                if (g.opened) {
                    c.mutex.lockUncancelable(c.io);
                    _ = c.book.close(path);
                    c.mutex.unlock(c.io);
                }
                return null;
            },
            else => return lost(e),
        };
```

The doc comment of `give` becomes:

```zig
    /// R15: `didOpen` (version 1) or `didChange` (the next version, the whole text), then
    /// `didSave`; a `didClose` first for the file that makes room. Null when the text is not
    /// UTF-8, the server is not ready, the message would be over 16 MiB (R14), a send failed
    /// (the server is then broken, or being stopped), or the deadline passed before a send.
    /// The sends must be done by `deadline` (awake ms, R18). C1 R32: when the deadline passes
    /// during the eviction's `didClose`, nothing more is sent and the file is not in the book.
```

Replace `SendError` and the top of `sendLocked`:

```zig
    /// `Late`: the deadline had passed before the write (C1 R32): nothing was sent.
    const SendError = error{ OutOfMemory, TooLarge, Closed, Canceled, Late };

    /// One framed message, under `write_mutex`, written under cancel protection: a cancel never
    /// leaves half a frame in the pipe. A blocked write ends at its deadline, when the watch
    /// kills the group (R18). A deadline that has passed never arms the watch (C1 R32).
    fn sendLocked(c: *Client, body: []const u8, deadline: i64) SendError!void {
        // The reader's frames go first: `initialized` before any `didOpen`.
        try c.flushLocked();
        if (!c.stdin_open) return error.Closed;
        if (nowMs(c.io) >= deadline) return error.Late;
        const framed = try frame.encode(c.gpa, body);
        defer c.gpa.free(framed);
        c.write_deadline.store(deadline, .release);
        defer c.write_deadline.store(0, .release);
        const was = c.io.swapCancelProtection(.blocked);
        defer _ = c.io.swapCancelProtection(was);
        c.stdin.writeStreamingAll(c.io, framed) catch return error.Closed;
    }
```

Replace `lost` at the end of the file:

```zig
fn lost(e: Client.SendError) error{ OutOfMemory, Canceled }!?docs.Sent {
    return switch (e) {
        error.Canceled => error.Canceled,
        error.OutOfMemory => error.OutOfMemory,
        error.TooLarge, error.Closed, error.Late => null,
    };
}
```

(`flushLocked` keeps its own deadline, `now + reader_write_ms`, and `shutdown`'s sends use `now + reply_wait_ms`: neither has passed when the write starts. `close`'s `_ = try lost(e)` handles `Late` through `lost`.)

- [ ] **Step 4: Run the R32 test and the client's tests**

Run: `zig build test -Dtest-filter="C1 R32" --summary failures`
Expected: PASS.
Run: `zig build test -Dtest-filter="M4a R1" --summary failures`
Expected: PASS (the client's and manager's M4a R13–R18 tests, including "a give whose deadline passes while another send holds the write lock sends nothing").

- [ ] **Step 5: Write the failing R33 tests**

Append to `src/lsp/manager_test.zig`:

```zig
test "C1 R33: a call that holds a client past release_wait_ms makes leaked() true after shutdown; none does not" {
    {
        const r = try Run.create();
        defer r.deinit();
        r.start(try r.fake("{\"log\":\"LOG\"}"), true, .{});
        _ = try r.write("a.zig", "fine");
        r.m.?.shutdown();
        try testing.expect(!r.m.?.leaked());
    }
    const r = try Run.create();
    defer r.deinit();
    r.start(try r.fake("{\"log\":\"LOG\"}"), true, .{});
    _ = try r.write("a.zig", "fine");
    const m = &r.m.?;
    const h = hold(m).?;
    try testing.expect(!m.leaked());
    m.shutdown();
    try testing.expect(m.leaked());
    try testing.expectEqual(.stopped, h.c.stateNow()); // still valid memory
    m.letGo(h.id);
}

test "C1 R33: with every orphan place taken, a client left to its call makes leaked() true" {
    const r = try Run.create();
    defer r.deinit();
    r.start(try r.fake("{\"log\":\"LOG\"}"), true, .{});
    _ = try r.write("a.zig", "fine");
    const m = &r.m.?;
    const h = hold(m).?;
    // Every orphan place taken, by ids no place has: `orphanLocked` finds no room.
    {
        m.mutex.lockUncancelable(io);
        defer m.mutex.unlock(io);
        for (&m.orphans, 0..) |*o, i| o.* = .{ .id = 1000 + @as(u32, @intCast(i)), .client = h.c, .refs = 1 };
    }
    try testing.expect(!m.leaked());
    const t0 = rig.nowMs();
    m.setTrusted(false);
    while (places(m) > 0 and rig.nowMs() - t0 < 2500) try io.sleep(.fromMilliseconds(10), .awake);
    try testing.expectEqual(@as(usize, 0), places(m));
    try testing.expect(m.leaked());
    // The test's own cleanup: the stand-ins go, and the client left for good is freed here.
    {
        m.mutex.lockUncancelable(io);
        defer m.mutex.unlock(io);
        for (&m.orphans) |*o| o.* = null;
    }
    m.letGo(h.id); // no place and no orphan has the id: nothing
    h.c.destroy();
}
```

Append to the tests at the end of `src/runtime/runtime.zig`:

```zig
test "C1 R33: Runtime.leaked is true when either manager leaked" {
    const r = try McpRig.init("{\"model\":\"fake/m\"}");
    defer r.deinit();
    try std.testing.expect(!r.rt.leaked());
    r.rt.lsp.leaks.store(true, .release);
    try std.testing.expect(r.rt.leaked());
    r.rt.lsp.leaks.store(false, .release);
    r.rt.mcp.leaks.store(true, .release);
    try std.testing.expect(r.rt.leaked());
    // Nothing really leaked: `r.deinit` frees as usual.
    r.rt.mcp.leaks.store(false, .release);
    try std.testing.expect(!r.rt.leaked());
}
```

Append to `src/cli/ask_test.zig`:

```zig
fn lspLeaked(rt: *runtime.Runtime) void {
    rt.lsp.leaks.store(true, .release);
}

test "C1 R33: cx ask sets mcp_leaked when only the language servers leaked" {
    const h = try Harness.init(text_script);
    defer h.deinit();
    var out: std.Io.Writer.Allocating = .init(h.gpa);
    defer out.deinit();
    var err: std.Io.Writer.Allocating = .init(h.gpa);
    defer err.deinit();
    var leaked = false;
    // `execute` leaves a leaked runtime allocated (no `rt.deinit`), so the runtime lives in an
    // arena of its own over `page_allocator`, freed here, not in `std.testing.allocator`.
    var own = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer own.deinit();
    const code = try ask.execute(.{
        .gpa = own.allocator(),
        .io = h.io,
        .env = &h.env,
        .cwd = h.repo,
        .stdin_text = null,
        .handle_sigint = false,
        .mcp_leaked = &leaked,
        .started = lspLeaked,
    }, try ask.parseAskArgs(&.{ "--model", "fake/m", "say", "hi" }), &out.writer, &err.writer);
    try std.testing.expectEqual(@as(u8, 0), code);
    try std.testing.expectEqualStrings("hello from fake\n", out.written());
    try std.testing.expect(leaked);
}
```

Append to the tests at the end of `src/acp/sessions.zig`:

```zig
test "C1 R33: a project whose runtime leaked is left allocated: no rt.deinit, no destroy" {
    var h: Home = undefined;
    try h.init("{\"model\":\"fake/m\"}", .{});
    defer h.deinit();
    // The leaking project lives in an arena of its own, freed here at the end, so that
    // `std.testing.allocator` sees none of it.
    var own = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer own.deinit();
    const oa = own.allocator();
    const p0 = try h.dir(oa, "p0");
    var warn: std.Io.Writer.Allocating = .init(oa);
    const rt = try runtime.Runtime.initWith(oa, T.io, &h.env, p0, &warn.writer);
    const set = try skills.find(oa, T.io, rt.home, rt.root);
    const p = try oa.create(Project);
    p.* = .{ .rt = rt, .skills = set };
    rt.lsp.leaks.store(true, .release);
    p.close(oa);
    // `rt.deinit` would have freed `rt.cwd` (its bytes overwritten in a debug build).
    try T.expectEqualStrings(p0, rt.cwd);
    try T.expect(rt.leaked());
    // The servers did end.
    try T.expect(rt.lsp.closed);
}
```

- [ ] **Step 6: Run the R33 tests to see them fail**

Run: `zig build test -Dtest-filter="C1 R33" --summary failures`
Expected: FAIL to compile: `no field named 'leaks' in struct 'manager.Manager'` (then `no field named 'leaked'` in `Runtime`, `no field named 'started'` in `ask_cmd.Ctx`).

- [ ] **Step 7: Write the R33 implementation**

In `src/lsp/manager.zig`, in `Manager`, after `closed: bool = false,` add:

```zig
    /// C1 R33: a client was left to calls that may still `letGo` through this manager
    /// (`leaked`).
    leaks: std.atomic.Value(bool) = .init(false),
```

At the end of `Manager.shutdown`, after `for (left) |l| if (l) |c| c.destroy();`, add:

```zig
        // C1 R33: a call still holds a client, now or from an earlier retire, and its `letGo`
        // will lock `mutex`: the manager must outlive it, so its owner ends the process instead
        // of freeing (`leaked`).
        m.mutex.lockUncancelable(m.io);
        defer m.mutex.unlock(m.io);
        for (m.orphans) |o| if (o != null) m.leaks.store(true, .release);
```

Replace `orphanLocked`:

```zig
    /// Keeps `c` for the calls that still hold it; with no room, it is left to them for good,
    /// and the manager counts as leaked (C1 R33).
    fn orphanLocked(m: *Manager, id: u32, c: *Client, refs: u32) void {
        for (&m.orphans) |*o| if (o.* == null) {
            o.* = .{ .id = id, .client = c, .refs = refs };
            return;
        };
        m.leaks.store(true, .release);
    }
```

After `letGo`, add:

```zig
    /// C1 R33: true when `shutdown` left a client to the calls that hold it, or a client was
    /// left to its calls with no orphan place. A call may then still `letGo`, which locks
    /// `mutex`: the owner ends the process instead of calling `deinit`, as for MCP's leak.
    pub fn leaked(m: *const Manager) bool {
        return m.leaks.load(.acquire);
    }
```

In `src/runtime/runtime.zig`, after `shutdownServers`, add:

```zig
    /// C1 R33: an MCP transport or a language server's client was left to a task or call that
    /// may still use this runtime. Front ends check it after `shutdownServers` and end the
    /// process instead of calling `deinit`.
    pub fn leaked(self: *const Runtime) bool {
        return self.mcp.leaked() or self.lsp.leaked();
    }
```

In `src/ui/run.zig`, in the leave path, replace:

```zig
        // A transport left a task stuck where no cancel reaches it: std's exit would wait for it.
        const mcp_leaked = if (ui.rt) |rt| rt.mcp.leaked() else false;
```

with:

```zig
        // A transport left a task stuck where no cancel reaches it (std's exit would wait for
        // it), or a language server's client was left to a call (C1 R33): no freeing.
        const leaked = if (ui.rt) |rt| rt.leaked() else false;
```

and, a few lines below, `if (!walk_ended or mcp_leaked) ui.endProcess();` with:

```zig
        if (!walk_ended or leaked) ui.endProcess();
```

In `src/cli/ask_cmd.zig`, in `Ctx`, replace the `mcp_leaked` field and its doc with:

```zig
    /// M3a R17, C1 R33: set after the servers ended: whether an MCP transport left a task stuck
    /// where no cancel reaches it, or a language server's client was left to a call
    /// (`Runtime.leaked`), so that the process must end through `std.process.exit`.
    mcp_leaked: ?*bool = null,
    /// Tests only: runs once the runtime exists.
    started: ?*const fn (*runtime.Runtime) void = null,
```

At the top of `src/cli/ask_cmd.zig`, after `const std = @import("std");`, add `const builtin = @import("builtin");` (the file has no such import yet).

In `execute`, replace `defer rt.deinit();` with the lines below. The shutdown `defer` below it runs first (defers run last first), so `rt.leaked()` is final when this one runs; a leaked runtime is left allocated, so `lsp.Manager.deinit` is never reached while a call can still `letGo` (R33):

```zig
    // C1 R33: a call may still use a leaked runtime: it stays allocated until the process ends.
    defer if (!rt.leaked()) rt.deinit();
    if (builtin.is_test) if (ctx.started) |f| f(rt);
```

and in the shutdown `defer` block replace `if (ctx.mcp_leaked) |flag| flag.* = rt.mcp.leaked();` with:

```zig
        if (ctx.mcp_leaked) |flag| flag.* = rt.leaked();
```

In `src/cli/workflow_cmd.zig`, replace the `Ctx.mcp_leaked` doc `/// As in `ask_cmd.Ctx`: an MCP server left a stuck task.` with:

```zig
    /// As in `ask_cmd.Ctx`: an MCP server left a stuck task, or a language server's client was
    /// left to a call (`Runtime.leaked`, C1 R33).
```

and in `runArgs` replace `defer rt.deinit();` (right after `Runtime.initWith`) with:

```zig
    // C1 R33: as in `ask_cmd.execute`: a leaked runtime stays allocated. The shutdown `defer`
    // below runs first, so `rt.leaked()` is final here.
    defer if (!rt.leaked()) rt.deinit();
```

and in `runArgs`'s shutdown `defer` replace `if (ctx.mcp_leaked) |flag| flag.* = rt.mcp.leaked();` with:

```zig
        if (ctx.mcp_leaked) |flag| flag.* = rt.leaked();
```

In `src/acp/sessions.zig`, replace `Project.close`:

```zig
    fn close(p: *Project, gpa: std.mem.Allocator) void {
        p.skills.deinit();
        // M4a R20: a closing project's language servers end alongside its MCP servers.
        p.rt.shutdownServers();
        // C1 R33: a task or call may still use the runtime: it stays allocated, and `p` too.
        if (p.rt.leaked()) return;
        p.rt.deinit();
        gpa.destroy(p);
    }
```

- [ ] **Step 8: Check the sizes**

Run: `wc -l src/lsp/client.zig src/lsp/manager.zig src/runtime/runtime.zig src/ui/run.zig src/cli/ask_cmd.zig src/cli/workflow_cmd.zig src/acp/sessions.zig src/lsp/client_test.zig src/lsp/manager_test.zig src/cli/ask_test.zig`
Expected: every file under 1,500 (about 680, 630, 910, the same as before plus 1 for `run.zig`, 598, 401, 815, 530, 575, 740).

- [ ] **Step 9: Run the narrow tests**

Run: `zig build test -Dtest-filter="C1 R33" --summary failures`
Expected: PASS.
Run: `zig build test -Dtest-filter="M4a R20" --summary failures`
Expected: PASS (shutdown and orphan tests unchanged).
Run: `zig build test -Dtest-filter="M3c R13" --summary failures`
Expected: PASS (projects still close and free).

- [ ] **Step 10: Run `task ci` and commit**

Run: `task ci`
Expected: exit 0.

```bash
git add src/lsp/client.zig src/lsp/manager.zig src/runtime/runtime.zig src/ui/run.zig src/cli/ask_cmd.zig src/cli/workflow_cmd.zig src/acp/sessions.zig src/lsp/client_test.zig src/lsp/manager_test.zig src/cli/ask_test.zig
git commit -m "fix(lsp): nothing is sent after a late eviction; the manager reports a leak and Runtime.leaked keeps a leaked runtime (C1 R32, R33)

Claude-Session: https://claude.ai/code/session_013kg9L3isTJdk8x68gw6yuv"
```

---

### Task 16: The test guard's line cap and cancel points, then the size baseline

**Implements:** R34, R5

**Files:**
- Modify: `src/workflow/red_diff.zig`: file doc comment; new `max_file_lines`, `cancel_every`; `guard` (new `cancel` parameter, error `Cancelled`); `fileLines` (count first, size once, cancel checks); `containsRun` (cancel checks); the existing tests' `guard` calls
- Modify: `src/workflow/tdd_steps.zig`: the green loop's `red_diff.guard` call in the task's green step (about line 175)
- Modify: `scripts/size-baseline.txt` (R5, last)
- Test: `src/workflow/red_diff.zig` (tests), `src/workflow/tdd_test.zig`

**Interfaces:**
- Consumes: `red_diff.guard(a: std.mem.Allocator, io: std.Io, dir: []const u8, list: []const Block) error{ OutOfMemory, Canceled }!Guard` (today); `red_diff.max_file_bytes = 4 << 20`; `red_diff.changed_text`; `shared.regular_file.open`, `shared.regular_file.readOpenAlloc`; `steps.Ctx.parts.cancel` (`*std.atomic.Value(bool)`, `subagent.child.ChildParts`), `steps.Ctx.cancelled()`; `tdd_test.zig`'s `Rig.init`, `Rig.checkSequence`, `Rig.cancelAt`, `Rig.stderr`, `Rig.tree`, `runOne`, `test_turn`, `genuine`, `runs`, `says`; `scripts/check-size-budget.sh` (warns at ≥ 51,200 bytes over the baseline).
- Produces (`workflow.red_diff`):
  - `max_file_lines = 262_144`, `cancel_every = 4096`;
  - `guard(a, io, dir, list, cancel: *const std.atomic.Value(bool)) error{ OutOfMemory, Canceled, Cancelled }!Guard`: `error.Cancelled` when `cancel` is seen set.

- [ ] **Step 1: Write the failing tests**

In `src/workflow/red_diff.zig`, after `const testing = std.testing;` in the test section, add:

```zig
/// The guard's cancel flag, never set.
const no_cancel: std.atomic.Value(bool) = .init(false);

/// `n` lines of `x`, each ending in `\n`, in `a`.
fn xLines(a: std.mem.Allocator, n: usize) ![]u8 {
    const out = try a.alloc(u8, 2 * n);
    @memset(out, '\n');
    var i: usize = 0;
    while (i < out.len) : (i += 2) out[i] = 'x';
    return out;
}
```

Give every existing `guard(a, testing.io, dir, …)` call in the tests `&no_cancel` as a last argument. Five of the six have no parenthesis in their arguments:

Run: `perl -pi -e 's/guard\(a, testing\.io, dir, ([^()]*)\)/guard(a, testing.io, dir, $1, &no_cancel)/g' src/workflow/red_diff.zig && grep -c "&no_cancel)" src/workflow/red_diff.zig`
Expected: `5`.

The sixth, in "M4b-2 R9: the guard passes when every block is in its file …", becomes:

```zig
    try testing.expect(!(try guard(a, testing.io, dir, &.{.{ .path = "src/t.zig", .lines = &.{"try f();"} }}, &no_cancel)).ok);
```

Append to `src/workflow/red_diff.zig`:

```zig
test "C1 R34: the guard reads at most 262,144 lines of a file; one more counts as changed" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", a);
    try testing.expectEqual(@as(usize, 262_144), max_file_lines);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "cap.txt", .data = try xLines(a, max_file_lines) });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "over.txt", .data = try xLines(a, max_file_lines + 1) });
    try testing.expect((try guard(a, testing.io, dir, &.{.{ .path = "cap.txt", .lines = &.{"x"} }}, &no_cancel)).ok);
    const g = try guard(a, testing.io, dir, &.{.{ .path = "over.txt", .lines = &.{"x"} }}, &no_cancel);
    try testing.expect(!g.ok);
    try testing.expectEqualStrings(changed_text ++ "over.txt", g.message);
}

test "C1 R34: a set cancel flag ends the guard within 100 ms, while splitting and while searching" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", a);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "big.txt", .data = try xLines(a, max_file_lines) });
    var cancel: std.atomic.Value(bool) = .init(true);
    const t0 = std.Io.Timestamp.now(testing.io, .awake).toMilliseconds();
    try testing.expectError(error.Cancelled, guard(a, testing.io, dir, &.{.{ .path = "big.txt", .lines = &.{ "x", "y" } }}, &cancel));
    try testing.expect(std.Io.Timestamp.now(testing.io, .awake).toMilliseconds() - t0 < 100);
    // Each loop looks at the flag on its own.
    try testing.expectError(error.Cancelled, fileLines(a, testing.io, dir, "big.txt", &cancel));
    cancel.store(false, .release);
    const lines = (try fileLines(a, testing.io, dir, "big.txt", &cancel)).?;
    try testing.expectEqual(@as(usize, max_file_lines), lines.len);
    cancel.store(true, .release);
    try testing.expectError(error.Cancelled, containsRun(lines, &.{ "x", "y" }, &cancel));
    // Unset, the search goes through every start position and finds no run.
    cancel.store(false, .release);
    try testing.expect(!(try containsRun(lines, &.{ "x", "y" }, &cancel)));
}

test "C1 R34: the line count matches the split: a last line without a newline counts, a final newline adds none" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", a);
    const Case = struct { data: []const u8, lines: []const []const u8 };
    for ([_]Case{
        .{ .data = "", .lines = &.{} },
        .{ .data = "\n", .lines = &.{""} },
        .{ .data = "a", .lines = &.{"a"} },
        .{ .data = "a\n", .lines = &.{"a"} },
        .{ .data = "a\nb", .lines = &.{ "a", "b" } },
        .{ .data = "a\n\n", .lines = &.{ "a", "" } },
    }) |x| {
        try tmp.dir.writeFile(testing.io, .{ .sub_path = "f.txt", .data = x.data });
        const got = (try fileLines(a, testing.io, dir, "f.txt", &no_cancel)).?;
        try testing.expectEqual(x.lines.len, got.len);
        for (x.lines, got) |want, have| try testing.expectEqualStrings(want, have);
    }
}
```

Append to `src/workflow/tdd_test.zig`:

```zig
test "C1 R34: a cancel during the test guard ends the task CANCELLED before its verdict" {
    // The implement turn changes a test line, so a guard that ran to the end would say so.
    const r = try Rig.init(.{ .script = test_turn ++ genuine ++
        runs("Implement task 1 of", "printf changed > greet_test.txt && printf hello > greet.txt") ++ says("Implement task 1 of", "DONE") });
    defer r.deinit();
    try r.checkSequence("fp");
    // Set as `check passed` is written, just before the guard runs.
    r.cancelAt("task 1: check passed\n");
    const tr = try runOne(r, try r.tree("wf-plan"));
    errdefer std.debug.print("{s}\n", .{r.stderr()});
    try testing.expectEqual(report.Status.cancelled, tr.status);
    try testing.expectEqual(@as(u32, 1), tr.commits);
    try testing.expect(std.mem.endsWith(u8, r.stderr(), "task 1: check passed\ntask 1: CANCELLED\n"));
}
```

- [ ] **Step 2: Run the tests to see them fail**

Run: `zig build test -Dtest-filter="C1 R34" --summary failures`
Expected: FAIL to compile: `root source file struct 'red_diff' has no member named 'max_file_lines'` (and `guard` called with 5 arguments, expected 4).

- [ ] **Step 3: Write the implementation**

In `src/workflow/red_diff.zig`, replace the file doc comment's last two lines:

```zig
//! byte. It opens files without following symlinks, only regular ones of at most 4 MiB and
//! 262,144 lines, and only inside the tree; anything else counts as changed. C1 R34: it looks
//! at the run's cancel flag every 4,096 lines it splits and every 4,096 places it searches.
```

After `pub const max_names = 20;` add:

```zig
/// C1 R34: the most lines the guard reads of a file; a file with more counts as changed.
pub const max_file_lines = 262_144;
/// C1 R34: lines split, or start positions searched, between two looks at the cancel flag.
pub const cancel_every = 4096;
```

Replace `guard`:

```zig
/// R9: whether every block of `list` is in its file in the tree at `dir` (absolute), as whole
/// consecutive lines, byte for byte. Each file is read once per run of its blocks. C1 R34:
/// `error.Cancelled` once `cancel` is seen set, every `cancel_every` lines split or start
/// positions searched.
pub fn guard(a: std.mem.Allocator, io: std.Io, dir: []const u8, list: []const Block, cancel: *const std.atomic.Value(bool)) error{ OutOfMemory, Canceled, Cancelled }!Guard {
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    var missing: std.ArrayList([]const u8) = .empty;
    var open_path: ?[]const u8 = null;
    var lines: ?[]const []const u8 = null;
    for (list) |b| {
        const same = if (open_path) |p| std.mem.eql(u8, p, b.path) else false;
        if (!same) {
            _ = scratch.reset(.retain_capacity);
            open_path = b.path;
            lines = try fileLines(scratch.allocator(), io, dir, b.path, cancel);
        }
        if (lines) |have| if (try containsRun(have, b.lines, cancel)) continue;
        if (!named(missing.items, b.path)) try missing.append(a, b.path);
    }
    if (missing.items.len == 0) return .{ .ok = true };
    return .{ .ok = false, .message = try messageOf(a, missing.items) };
}
```

Replace `fileLines`' doc comment and signature, and its tail from `var out: std.ArrayList([]const u8) = .empty;` to the end of the function:

```zig
/// The lines of the file `rel` in `dir`, split on `\n` (a last line without one counts); null
/// when the guard counts the file as changed: an absolute path, a `..` or empty component, a
/// symlink or non-folder on the way, a file that is a symlink, not regular, over 4 MiB, over
/// 262,144 lines (C1 R34), or not there. `error.Cancelled` when `cancel` is seen set.
fn fileLines(a: std.mem.Allocator, io: std.Io, dir: []const u8, rel: []const u8, cancel: *const std.atomic.Value(bool)) error{ OutOfMemory, Canceled, Cancelled }!?[]const []const u8 {
```

```zig
    // C1 R34: the count first: past `max_file_lines` the file counts as changed, and the list
    // is sized once. The empty piece after a final `\n` is no line.
    const open_end = bytes.len > 0 and bytes[bytes.len - 1] != '\n';
    const n = std.mem.count(u8, bytes, "\n") + @intFromBool(open_end);
    if (n > max_file_lines) return null;
    const out = try a.alloc([]const u8, n);
    var it = std.mem.splitScalar(u8, bytes, '\n');
    for (out, 0..) |*line, i| {
        if (i % cancel_every == 0 and cancel.load(.acquire)) return error.Cancelled;
        line.* = it.next().?;
    }
    return out;
}
```

Replace `containsRun`:

```zig
/// `want` is in `lines` as whole consecutive lines. C1 R34: `error.Cancelled` when `cancel` is
/// seen set, looked at every `cancel_every` start positions.
fn containsRun(lines: []const []const u8, want: []const []const u8, cancel: *const std.atomic.Value(bool)) error{Cancelled}!bool {
    if (want.len > lines.len) return false;
    var i: usize = 0;
    while (i + want.len <= lines.len) : (i += 1) {
        if (i % cancel_every == 0 and cancel.load(.acquire)) return error.Cancelled;
        for (want, lines[i..][0..want.len]) |x, y| {
            if (!std.mem.eql(u8, x, y)) break;
        } else return true;
    }
    return false;
}
```

In `src/workflow/tdd_steps.zig`, replace the guard call in the green loop:

```zig
            const g = red_diff.guard(a, c.io, path, list, c.parts.cancel) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Canceled => {
                    c.io.recancel();
                    return .cancelled;
                },
                // C1 R34: the run's cancel, seen while the guard split or searched a file.
                error.Cancelled => return .cancelled,
            };
```

- [ ] **Step 4: Check the sizes**

Run: `wc -l src/workflow/red_diff.zig src/workflow/tdd_steps.zig src/workflow/tdd_test.zig`
Expected: about 625, 213 and 388; all under 1,500.

- [ ] **Step 5: Run the narrow tests**

Run: `zig build test -Dtest-filter="C1 R34" --summary failures`
Expected: PASS.
Run: `zig build test -Dtest-filter="M4b-2 R" --summary failures`
Expected: PASS (the guard's M4b-2 R9 tests, the R13 cancel test, and the `workflow_red_diff` fuzz target's corpus, which calls `blocks` and `decodePath` only).

- [ ] **Step 6: Run `task ci` and commit**

Run: `task ci`
Expected: exit 0.

```bash
git add src/workflow/red_diff.zig src/workflow/tdd_steps.zig src/workflow/tdd_test.zig
git commit -m "fix(workflow): the test guard reads at most 262,144 lines of a file and looks at the cancel flag every 4,096 lines (C1 R34)

Claude-Session: https://claude.ai/code/session_013kg9L3isTJdk8x68gw6yuv"
```

This is C1's last code commit. The steps below change only `scripts/size-baseline.txt`.

- [ ] **Step 7: Refresh the size baseline (R5)**

On macOS arm64, with no tracked changes at the commit of Step 6 (untracked files, such as a plan file not yet committed, do not change the binary):

Run: `git status --porcelain --untracked-files=no && task build:release && wc -c < zig-out/bin/cx | tr -d ' ' > scripts/size-baseline.txt && cat scripts/size-baseline.txt && wc -c < zig-out/bin/cx`
Expected: no `git status` output (no tracked file changed); then the same number twice (bytes, at most 5242880).

- [ ] **Step 8: Check the budgets**

Run: `task bench`
Expected: exit 0; it prints `cx binary: <n> bytes (limit 5242880)` with `<n>` the number in `scripts/size-baseline.txt`, no `::warning::binary grew` line, and the startup timer's two `median` lines (Task 2's timer when hyperfine is missing).

- [ ] **Step 9: Run `task ci` and commit**

Run: `task ci`
Expected: exit 0, with no "binary grew … since baseline" warning.

```bash
git add scripts/size-baseline.txt
git commit -m "chore(budget): refresh the size baseline from C1's last code commit (C1 R5)

Claude-Session: https://claude.ai/code/session_013kg9L3isTJdk8x68gw6yuv"
```
