# cx C1: Flaky Tests, Budgets and Real Bugs Design

## Goal

C1 is cx's first cleanup milestone. It fixes three flaky tests, makes the startup budget really run in `task ci` without hyperfine, refreshes the size baseline, carries out four decisions the owner has made (D1–D4), and fixes every bug the triage confirmed open. It adds no feature.

## Context

- **Source of the items.** The triage of main @ 0b25062 lists B1–B34 and F1–F3 with file:line evidence. Every OPEN item below was checked again against the code at 0b25062 before its requirement was written. The line numbers here are from that commit.
- **Flaky tests.**
  - F1: `src/mcp/manager_test.zig:298` "R17: shutdown ends every server at once, closing stdin first" reads the fake's log once after `Manager.shutdown` (:308) and wants exactly 3 `stdin_closed` lines (:309). `Stdio.shutdown` (`src/mcp/stdio.zig:165-203`) closes stdin, waits the grace (`graceMs`, :154-160, one deadline shared by all servers), then sends SIGKILL. The fake lingers 30 s, so every server is killed at the end of the grace. A fake that was not scheduled in that window never writes its line. The sibling test at :318 already asserts only that the groups are gone (`startedGroupsGone`). The single-server test `src/mcp/stdio_test.zig:236` keeps the "stdin first" proof with `p.waitLog`.
  - F2: `tests/e2e/ui.zig:777` "R27: /clear forgets what was read, stops jobs and starts a new session". After `t.see("new session")` (:792) it checks the job's group and sends `change it\r` at once. The first half of the test waits with `idle(t)` and `settle()` (:788-789) before it sends a command. The second half does not. Reading found no other race that can fail the test: the last assertion (:803-805) holds whichever request the fake logged last.
  - F3: `tests/e2e/ui.zig:575` "R11: Esc stops a running command and a permission prompt in time". After the second Esc it waits for screen text only (:602-603), takes a snapshot count of `(cancelled, ` (:604, `Term.count` does not wait, `tests/e2e/term.zig:168`), then reads the session log once (:606) and wants 2 `turn_end` records (:607). The second turn's `turn_end` is written when `runTurn` returns, after the cards are painted. The first round waits for `\ncancelled\n` (:593); the second does not.
  - The e2e step (`build.zig:126-140`) has no test filter; the unit step has `-Dtest-filter` (:95-100).
- **Budgets.**
  - `scripts/bench-startup.sh` exits 0 with "hyperfine not installed; skipping startup budget" when hyperfine is missing. It writes a fixed `/tmp/cx-bench.json`. CI installs hyperfine (`.github/workflows/ci.yml`); a local `task ci` without it never checks the 5 ms budget.
  - `scripts/check-size-budget.sh` fails above 5 MiB and warns when the binary grew 50 KiB or more over `scripts/size-baseline.txt`, which holds `1017216`. M1a set it with `task build:release && wc -c < zig-out/bin/cx > scripts/size-baseline.txt` (plan `2026-12-11-cx-m1a-headless-core.md:7260`). `task bench` runs both after `build:release`.
- **Child processes (D4, B34).** `src/shared/process.zig` (1,279 lines): `Command.spawn` asserts `pgid == 0`, takes a place in the `groups` table, and calls `std.process.spawn`. `run`/`runSplit` use it (`runLimited`, :459). Callers: `src/tools/shell_tool.zig:92`, `src/hooks/run.zig:105`, `src/workflow/check.zig:102`, `src/vcs/git.zig:85`, `src/auth/keychain.zig:20,50`, `src/auth/google_cloud.zig:260`. `src/tools/shell_jobs.zig:259` (background jobs), `src/mcp/stdio.zig:75` and `src/lsp/client.zig:135` call `Command.spawn` directly. `launchDetached` (:95) is the browser opener. Nothing calls `setsid`. Zig 0.17.1's `std.process.SpawnOptions` has `pgid` but no session option; `Io.Threaded.spawnPosix` forks on Linux and uses `posix_spawn` on macOS. So a command the model runs can open `/dev/tty` and read from or write to the user's terminal.
- **Sessions (D1, B13, B31).** `session.Store.newest` (`src/session/store.zig:244-268`) picks the greatest id in `index.jsonl`: the session created last. `Store.list` (:272-331) sorts by `meta.json`'s `updated_ms` and feeds `/resume`. `runtime.Conversation.open` uses `newest` for `.newest` (`src/runtime/conversation.zig:71-72`), which `cx -c` (`src/ui/load.zig:66`) and `cx ask -c` (`src/cli/ask_cmd.zig:420`) choose. `docs/ui.md:3` says `-c` takes the session "started last, even if you have used an older one since". The UI creates a new session in `runTurn` (`src/ui/run.zig:760-777`) before the turn, and a turn that a `UserPromptSubmit` hook blocks returns at :799-800 with the empty session left behind. `cx ask` opens its session before the turn too (`ask_cmd.zig:278`).
- **Model order (D2, B32).** `src/ui/load.zig:80-81` and `src/cli/ask_cmd.zig:288` use `--model`, then the session's recorded model, then the agent's model. `/agent X` (`src/ui/run.zig:415-420`, `chooseAgent`) sets the agent's model unless `--model` was given. `docs/agents.md:24` documents the start order.
- **UI.** `App.showOutput`/`App.output` (`src/ui/app.zig:395-421`, 1,302 lines) wrap all of up to 8 MiB (`bridge.max_output_bytes`) at once; `Ui.readOutput` (`src/ui/run.zig:697-709`) reads up to 8 MiB of a blob. `App.listKey` (`app.zig:616-634`) guards Enter on the trust list with `@max(seen_at, text_at, early_at)`; Up/Down give `.open`, which only sets `seen = false`. `Picker.rows` (`src/ui/picker.zig:115-127`) cuts the title at the width (`cut`, :152-162). `extension_commands.trust_title` is 61 columns; `src/ui/extension_test.zig:32,116` test only its first 50 bytes.
- **Gateway and auth.** `openai_chat.Wire.error` (`src/gateway/protocols/openai_chat.zig:141`) has only `message`; the decoder emits `.failure{ .kind = .http_status, .status = 500 }` (:180). `Attempt.decoderFailure` (`src/gateway/stream.zig:604-610`, 1,288 lines) classifies it by status, so a used-up quota sent mid-stream is retried as a server error. `recovery.quota_codes` and `quotaUsedUp` (`src/gateway/recovery.zig:63-82`) only see real HTTP bodies. `google_cloud.Tokens.invalidate` (`src/auth/google_cloud.zig:93`) takes no token and always marks the cache stale; `Credentials.invalidate` (`src/auth/credentials.zig:374`) calls it; ChatGPT's (`src/auth/chatgpt.zig:110`) drops only the rejected token.
- **Permissions.** `patterns.onePath` (`src/permissions/patterns.zig:202-203`) compares an absolute pattern as written against the target's given and real paths (:132-133); the pattern is never resolved. `permissions.Store.change` (`src/permissions/store.zig:123`) opens `permissions.lock` with `createFile`, which blocks for good on a FIFO. `auth/store.zig:163` (`auth.lock`) and `hooks/trust.zig:86` (`trusted.lock`) open their locks the same way. `shared.regular_file.open` (`src/shared/regular_file.zig:14`) is read-only and has no create.
- **Compaction.** `compactor.run.Outcome.cancelled` carries no charges (`src/compactor/run.zig:82`); a cancel only logs them (:111-113); `agent/compact.zig:56-59` charges nothing. `/cost` misses the cost until a resume replays the log.
- **Skills, hooks.** `skills.discover.load` (`src/skills/discover.zig:196-203`) reads `skill.file` again without the containment check that discovery made (:144-147). `hooks_glue.stopContinues` (`src/agent/hooks_glue.zig:163-195`) checks the cancel only on entry, then stores a block's feedback (:191).
- **MCP.** `Manager.destroyConn` (`src/mcp/manager.zig:555-580`) polls `c.calls == 0` with no deadline. `shared.jsonrpc.parseWithin` (`src/shared/jsonrpc.zig:60`) refuses a request whose id is not a string or integer; `mcp.Client.deliver` (`src/mcp/client.zig:187-191`) then fails the server.
- **Paths, worktrees, git.** `shared.paths.worktreeMain` (`src/shared/paths.zig:89-117`, 386 lines) trusts the `gitdir:` text of a `.git` file; it only refuses `/`, the root or above, and `/.resolve/`. `vcs.Worktrees.entryOf` (`src/vcs/worktrees.zig:389-419`) returns the first match in readdir order, by text or by real path. `vcs.repo.diffOf` (`src/vcs/repo.zig:139-148`) and `redDiff` (:155-161) pass revisions without a `--`.
- **Agents.** `subagent.discover.find` (`src/subagent/discover.zig:85-88`) reads `~/.cx/agents` and then `<root>/.cx/agents`; with the project root at `$HOME` they are one folder. `subagent.Runner.has` (`src/subagent/runner.zig:254-259`) checks every call prepared this turn; `pending_len` resets only in `deinit`. `agent.loop.runStep` (`src/agent/loop.zig:288-294`) sets `result.capped` only when the final step's reply was not cut off.
- **ACP.** `AcpSession.turn_no` lives in memory (`src/acp/sessions.zig:60`) and in the `remembered` list; `dispatch.turn` (`src/acp/dispatch.zig:470-474`) takes `max(turn_no + 1, userTurns + 1)`. `Sessions.load` (`sessions.zig:399-438`) runs `makeRoom` and `projectFor` before `Conversation.open` can say "not found". `Server.runJob` (`dispatch.zig:436-453`) maps `error.Canceled` to a `cancelled` stop with no `io.recancel()`, and `drainLoop` (:412) goes on.
- **LSP.** `lsp.Client.give` (`src/lsp/client.zig:203-239`) checks the deadline before the eviction's `didClose` and not after it. `lsp.Manager.shutdown` (`src/lsp/manager.zig:146-183`) leaves a client still used past `until` to its calls as an orphan; `orphanLocked` (:289-294) drops one silently when all 8 places are full; `letGo` (:299-317) locks the manager. The UI ends the process instead of freeing when `rt.mcp.leaked()` (`src/ui/run.zig:950,962`); `cx ask` (`src/cli/ask_cmd.zig:225`) and `cx workflow` (`src/cli/workflow_cmd.zig:253`) pass the same flag to `main`. ACP's `Project.close` (`src/acp/sessions.zig:36-41`) always calls `rt.deinit`. The LSP manager has no such flag.
- **Workflow.** `red_diff.fileLines` (`src/workflow/red_diff.zig:227-257`) appends every line of a file up to 4 MiB to a list with no count cap; `containsRun` (:268-277) is O(lines × block) with no cancel check. `tdd_steps` calls `guard` at `src/workflow/tdd_steps.zig:175`.
- **Fuzz targets** that already cover the touched parsers: `openai_chat_decode`, `mcp_messages` (calls `shared.jsonrpc.parse`), `session_replay`, `workflow_red_diff`.

## Scope and Non-Goals

- In:
  - F1, F2, F3;
  - the startup-budget fallback and the size baseline;
  - D1 (B31), D2 (B32), D3 (B33), D4 (B34);
  - the open bugs B1, B2, B4, B7, B8 (the lock only), B9 (the cost part), B10, B11, B12, B13, B14, B15, B16, B17, B18, B19, B20, B21, B22, B23, B24, B25, B29, B30;
  - the docs these change: `docs/ui.md`, `docs/agents.md`, `docs/permissions.md`, and one sentence in `docs/workflows.md` (R25's git floor).
- Out:
  - the HTTPS proxy CONNECT tunnel (release milestone);
  - backfilling tests that earlier milestones left out (C2);
  - UI polish (C3);
  - the nightly fuzz issue #1;
  - B5 (swallowed cancels: the triage found no case that must end a turn);
  - B8's unusable entries counting toward the 1,000-entry cap: by design;
  - the items the triage found fixed: B3, B6, B26, B27, B28, and B9's redaction part;
  - a new session (`setsid`) for hook commands and workflow checks: they are the user's own commands, not the model's, and keep the terminal as today;
  - a new session for git, Keychain and gcloud commands, MCP servers, language servers and the browser opener;
  - a pager for Ctrl-O.
- Dropped after checking: none. Every OPEN item in the triage (B1, B2, B4, B7–B25, B29, B30, B33) was confirmed at 0b25062. R17 also fixes `auth.lock` and `trusted.lock`, which are opened with `createFile` like `permissions.lock`.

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

## Requirements

### Flaky tests

- R1. (F1) The test "R17: shutdown ends every server at once, closing stdin first" no longer counts `stdin_closed` lines. It asserts that `shutdown` took under 3,000 ms and that all three started process groups are gone (`startedGroupsGone(r) == 3`). Its name drops "closing stdin first". The proof that stdin closes before the kill stays in `stdio_test.zig`'s single-server test, which waits for the line with `p.waitLog`.
- R2. (F2) In "R27: /clear forgets what was read, stops jobs and starts a new session", after `t.see("new session")` the test waits for an idle UI with `idle(t)` and `settle()`, as its first half does, before it sends `change it\r`. `zig build e2e` takes `-Dtest-filter=<text>` like `zig build test`, and a filtered e2e run is never answered from the cache.
- R3. (F3) In "R11: Esc stops a running command and a permission prompt in time", after the second Esc the test waits until the screen shows `\ncancelled\n` twice, and it reads the session log by polling until it holds 2 `{"turn_end":{"status":"cancelled"}}` records or `term.wait_ms` passes. Its count of `(cancelled, ` waits too. The e2e harness gains `Term.waitCount(text, n)` (waits until `text` appears exactly `n` times, up to `wait_ms`) and `Project.waitForSessionLogCount(needle, n, timeout_ms)`.

### Budgets

- R4. `scripts/bench-startup.sh` never skips. With hyperfine on `PATH` it works as today. Without it, or with `CX_BENCH_TIMER=zig`, it first runs `zig build bench-startup`, which only builds and installs a timing program, `scripts/bench_startup.zig`, for the host with optimize mode `.fast` (Zig 0.17.1's name for ReleaseFast) as `zig-out/bin/cx-bench-startup`. The script then runs `zig-out/bin/cx-bench-startup <bin>` itself, not through `zig build`, and passes its exit code on (`zig build` would turn every non-zero exit of a run step into 1). The program runs `<bin> --help` and `<bin> --version` each 10 times untimed, then 50 times timed. Each run starts the binary directly (no shell), with stdin, stdout and stderr on `/dev/null`, and is timed from just before the start to just after the wait with the monotonic clock (`std.Io.Timestamp.now(io, .awake)`). It prints `<bin> --help: median <x.xx> ms` and the same for `--version`. It exits 1 when a median is over 5.00 ms, and 2 when a run exits non-zero or cannot start. The script keeps its one retry for exit 1 only (exit 2 is final), says which timer it used, and writes hyperfine's JSON to a `mktemp` file it removes instead of `/tmp/cx-bench.json`.
- R5. `scripts/size-baseline.txt` holds the size in bytes of the macOS arm64 ReleaseSmall stripped binary built from C1's last code commit, written by `task build:release && wc -c < zig-out/bin/cx | tr -d ' ' > scripts/size-baseline.txt`. The binary stays ≤ 5 MiB.

### Child processes

- R6. (D4) `shared.process` can start a command in a new session. `Command.spawn` gets a third parameter, `extra: Command.Extra`, a struct with `new_session: bool = false`; today's callers pass `.{}`. `RunOptions` gets `new_session: bool = false`, which `run` and `runSplit` pass on. With it, cx's own fork/exec path (Design, "The new-session spawn") starts the child: `setsid()`, then the cwd, stdio, environment and `execve` steps that `std.process.spawn` does. The child has no controlling terminal, and its pid is its process group id and its session id. Signals are blocked in the parent across the fork, and the child sets every catchable signal to its default and empties its mask before `execve`, so the child never runs a cx signal handler. `spawn` returns only after `execve` succeeded or failed (a close-on-exec error pipe), so the group exists when `spawn` returns. A start error maps the child's errno to the same `std.process.SpawnError` values `std.process.spawn` gives for that errno. The `groups` table, `signal`, `waitExit`, `reap`, `endNow`, `killAll`, the TERM-then-KILL of a timeout or cancel, `AI_AGENT=cx` and `error.TooManyCommands` work as they do now. Without `new_session`, nothing changes.
- R7. (D4) Only commands the model runs start with `new_session = true`: the `shell` tool's commands and background shell jobs. Everything else keeps its process group in cx's session: hook commands, workflow checks, git, Keychain (`security`), gcloud, MCP servers, language servers and `launchDetached`. For the user: a command the model runs cannot read or write the terminal. A program that opens `/dev/tty` gets an error at once (`ENXIO`: "Device not configured" on macOS, "No such device or address" on Linux) instead of waiting for input. So `sudo` without `-S` or `-A`, an `ssh` password or passphrase prompt, `git` credential prompts and editors like `vim` fail fast. `docs/permissions.md` gets a section "Commands have no terminal" that says this, names the `shell` tool and background jobs, says hooks and workflow checks are not affected, and says how to work around it (run the command yourself, use `ssh-agent`, `sudo -A`, or a credential helper). `docs/hooks.md` and `docs/workflows.md` do not change.

### Sessions and models

- R8. (D1) `cx -c` and `cx ask -c` continue the project's top-level session that was used last: the greatest `updated_ms` in its `meta.json`, the order `/resume` lists. Equal times go to the greater id. A child session is never chosen. Sessions are read as `Store.list` reads them (at most `max_listed_metas`, newest ids first). With none, the error is as today. `docs/ui.md:3` says `-c` continues the session used last.
- R9. (B13) When the first message of a session that this turn created is blocked by a `UserPromptSubmit` hook, cx removes that session: its folder under `sessions/` is deleted, and the UI's next message starts a new session with the same `source` (`startup` or `clear`). This holds in the UI and in `cx ask` without `-c` or `-r`. A blocked message in an existing session leaves it as it is (M2c R17). A session whose folder is gone but whose `index.jsonl` line stays is skipped by `-c` (R8) and refused as not found by `-r`.
- R10. (D2) When an agent is chosen with `--agent` (UI and `cx ask`, with or without `-c`/`-r`), and that agent has a `model`, the starting model is the agent's model unless `--model` is given. The order becomes: `--model`; the agent's model, when `--agent` named an agent that was not refused; the session's recorded model; the model of the agent in effect without `--agent` (the session's agent or `default_agent`); `model` in config; `CX_MODEL`. Without `--agent`, a resumed session keeps its recorded model. This matches `/agent X`. `docs/agents.md:24` states the new order.

### UI

- R11. (B4) Ctrl-O wraps at most the first 256 KiB of the last call's output and prints at most the first 2,000 of the rows that gives. `Ui.readOutput` reads at most 256 KiB of a stored output. Past the row cap, a yellow note says `only the first 2000 rows are shown; <n> more rows`, where `<n>` is the number of wrapped rows of those 256 KiB that were not printed. Past the byte cap, the existing note `only the first <k> of <size> bytes are shown` follows.
- R12. (B10) On the trust question, Up and Down count as early keys: an Enter or Tab within `guard_ms` after an arrow does not answer, and it moves the guard on like any early key (`early_at = now`).
- R13. (D3, B33) A picker's title wraps onto more rows instead of being cut at the window's width. The title takes at most `max_rows - 1` rows (at least 1) and the list the rest. The trust question shows its whole title in a 40-column window.

### Gateway and auth

- R14. (B1) A Chat Completions stream whose `error` object has a `code` or `type` in `recovery.quota_codes` fails the turn at once as a client error with status 429, like an HTTP 429 with that code. It is not retried. Other stream errors behave as today. `Wire.error` reads `code` and `type`; only string values count.
- R15. (B2) `google_cloud.Tokens.invalidate` takes the rejected token and stays lock-free. It stores the token's Wyhash in a new atomic `rejected: std.atomic.Value(u64)` (0 means none; an empty token stores nothing; a hash of 0 is stored as 1). `bearer`, under its mutex, swaps `rejected` to 0 and wipes the cache only when the swapped value equals the hash of the cached token. So a 401 for a token that a refresh has already replaced leaves the fresh token in place. The `stale` flag goes. `Credentials.invalidate` passes the token it got.

### Permissions

- R16. (B7) An absolute deny or ask rule pattern also matches the real spelling of its folder. A new `permissions.resolveRules(arena, io, rules) error{ OutOfMemory, Canceled }![]types.Rule` copies the rules and, for each absolute pattern of a deny or ask rule, takes the longest leading part that has no glob character, resolves it with `realpath`, and sets `Rule.real_pattern` to `<real prefix><rest>` when it differs. It is called for user and project rules in `runtime.Runtime.initWith` before `permissions.State.init` (`src/runtime/runtime.zig:138-142`), and for each agent's rules in `subagent.discover.find`, so agent deny and ask rules get the second form too. A deny or ask rule matches a path when either form matches the given or the real path. An allow rule gets no second form and matches only as written, as before C1 (the given and the real path must both fit the pattern): a symlink committed in a repository must never widen a user's allow (allow `edit /home/u/work/proj/out/**` with a repository `out -> /home/u/bin` would otherwise allow edits in `/home/u/bin` without asking). Widening deny and ask is safe because it only makes them stricter. (Changed after the final whole-branch review.) When the prefix does not exist (yet), its nearest leading part that exists is resolved and the parts below it are kept as written, so deny `/tmp/out.txt` covers `/private/tmp/out.txt` before the file is made; glob characters in the resolved spelling are escaped with `\`. Another resolve error, or a resolved spelling equal to the pattern, gives no second form. On macOS, deny `/tmp/x` then denies `/private/tmp/x`, and deny `/private/tmp/x` still denies `/tmp/x`.
- R17. (B8) cx never blocks opening a lock file. `permissions.lock`, `auth.lock` and `trusted.lock` are opened through a new `shared.regular_file.openLock(io, path, permissions)`: create if missing, no truncate, `O_NOFOLLOW`, `O_NONBLOCK`, close-on-exec, no controlling terminal, then `fstat`; anything but a regular file is closed and gives `error.NotRegularFile`. The caller's message names the file, as for a bad `permissions.json` today.

### Compaction

- R18. (B9) A compaction that is cancelled after it made requests adds their cost to the live ledger. `Outcome.cancelled` carries the charges, and `agent/compact.zig` charges them as it does for `failed`. `/cost` right after the cancel shows them, and a resume does not count them twice.

### Skills and hooks

- R19. (B11) Loading a project skill's `SKILL.md` repeats discovery's check: the real path of the file must be inside the real project root. If not, the skill fails to load with `SKILL.md is now outside the project`. A user skill (`~/.cx/skills`) is not limited.
- R20. (B12) A Stop or SubagentStop hook's block stores no feedback and does not continue the turn when the turn was cancelled while the hook ran. `stopContinues` checks the cancel flag after the hooks fire and before it stores anything.

### MCP

- R21. (B14) `Manager.destroyConn` waits at most 5,000 ms for calls to end after `client.close`. Past that, it still shuts the transport down (`Stdio.shutdown` or `Http.shutdown`, which end the process group or the connection), marks the manager leaked (`leaks`, so `leaked()` is true and the process ends instead of freeing), and frees nothing: not the transport (`destroy` is not called on the `Stdio` or `Http`), the connection, its client or its arena. Calls that still hold the client keep valid memory.
- R22. (B15) A message from an MCP server that is a request (`jsonrpc` "2.0", a non-empty string `method`, an `id`) whose id is not a string or an integer is answered with `{"jsonrpc":"2.0","id":null,"error":{"code":-32600,"message":"Invalid Request"}}` through the outbox, under its cap. The server is not failed. Other messages that are not JSON-RPC still fail the server.

### Paths, worktrees and git

- R23. (B16) `worktreeMain` gives the main folder only when the link goes both ways: the `gitdir` file in `<common>/worktrees/<name>/` names `<real root>/.git` (compared by real path), and, for a non-bare repository, `<main>/.git` is a folder whose real path is `<common>`'s. Otherwise it gives null. The text of both files is parsed by a pure function covered by a new fuzz target `worktree_gitdir`.
- R24. (B20) `Worktrees.entryOf` prefers a byte match of `gitdir` over a real-path match, whatever the readdir order: it returns the first byte match, else the first real-path match.
- R25. (B30) `vcs.repo.diffOf` and `redDiff` put `--end-of-options` right before the revisions (after `--cached` and `--stat` when they are there) and `--` after them, so a revision that starts with `-` is never read as an option or as a path. `--end-of-options` needs git 2.24 or later (released November 2019); C1 makes that the floor for cx's git use and `docs/workflows.md` names it in one sentence.

### Agents and turns

- R26. (B17) When `<root>/.cx/agents` is the same folder as `~/.cx/agents` (same real path), agent discovery reads it once, as the user's folder. No "cannot replace" skips and no double count toward the 200-file cap.
- R27. (B18) A `task` call id is refused as a duplicate only when another `task` call of the same model reply has it. A reused id in a later step of the same turn runs. `tools.Spawner` gets an optional `beginReplyFn: ?*const fn (ctx: *anyopaque) void = null`, which `agent.loop.runBatch` calls once before it prepares a reply's calls. The runner numbers replies with it. `Pending` records its reply number, and `has`, `take` and `finished` match only entries of the current reply, so a prepared call of an earlier reply that never ran is never taken by a later call with the same id. Entries of earlier replies stay until `deinit`.
- R28. (B19) When the final step's reply is cut off while it calls tools, `result.capped` is true, as for a final step that is not cut off. A child then reports `step limit` and a workflow step says "step limit" instead of done.

### ACP

- R29. (B21) ACP turn ids never repeat in a session across processes. The session's `meta.json` gets `acp_turn` (default 0). Each time `dispatch.turn` takes a turn number (`src/acp/dispatch.zig:470-474`), it takes the number under the server's mutex as today, then, after unlocking and before the turn runs, stores it in `acp_turn` with the same read-modify-write as `recordChoice`, so no fsync happens while the mutex is held. So blocked turns, `/compact`, turns cancelled while servers start and turns that fail all count. `load` starts from the greatest of `acp_turn`, the remembered number and the history's user turns. A failed write is a warning, as for `updateMeta`.
- R30. (B22) `session/load` of an id that this project does not have returns -32002 "session not found" and neither closes an idle session nor starts a runtime. cx checks that the session's folder exists under the project's sessions before `makeRoom` and `projectFor`.
- R31. (B23) When a prompt's turn ends with `error.Canceled` (the drain task was cancelled), `runJob` answers it as `cancelled`, calls `io.recancel()`, and the drain loop stops. Prompts still in line are each answered with stop reason `cancelled`.

### LSP

- R32. (B24) In `lsp.Client.give`, when the deadline passes during the eviction's `didClose`, nothing more is sent: the file is taken out of the book and `give` returns null. A send never arms the write watch with a deadline that has passed.
- R33. (B25) The LSP manager reports a leak as the MCP manager does. `Manager.leaked()` is true when `shutdown` left a client to its calls or `orphanLocked` had no room. Where cx checks `rt.mcp.leaked()` (UI leave, `src/ui/run.zig:950`; `cx ask`, `src/cli/ask_cmd.zig:225`; `cx workflow`, `src/cli/workflow_cmd.zig:253`), it checks one new `Runtime.leaked()` instead, which is true when either manager leaked, and ends the process instead of freeing. ACP's `Project.close` (`src/acp/sessions.zig:36-41`) skips `rt.deinit` and the `gpa.destroy` of a project whose `rt.leaked()` is true, and leaves it allocated. `Manager.deinit` is never reached while a call can still `letGo`.

### Workflow

- R34. (B29) The test guard reads at most 262,144 lines of a file; a file with more counts as changed. The line list is sized once. `guard` takes the run's cancel flag and checks it every 4,096 lines while splitting and every 4,096 start positions in `containsRun`; a cancel ends the task CANCELLED as in M4b-2 R13.

## Design

### Units

| Unit | File | What it does | Depends on |
|---|---|---|---|
| F1 test | `src/mcp/manager_test.zig` | R1 | `startedGroupsGone` |
| e2e waits | `tests/e2e/ui.zig`, `tests/e2e/term.zig` (`waitCount`), `tests/e2e/harness.zig` (`waitForSessionLogCount`) | R2, R3 | — |
| e2e filter | `build.zig` | R2: `-Dtest-filter` passed to the e2e test's `filters`; `has_side_effects` already set | — |
| startup timer | `scripts/bench_startup.zig`, `build.zig` step `bench-startup`, `scripts/bench-startup.sh` | R4 | std only |
| size baseline | `scripts/size-baseline.txt` | R5 | `task build:release` |
| session spawn | new `src/shared/spawn.zig` (signal block, fork, signal reset, `setsid`, chdir, dup2, `PATH` search, `execve`, error pipe, errno mapping); `src/shared/process.zig` (`Command.Extra`, `Command.spawn`'s third parameter, `RunOptions.new_session`); every `Command.spawn` caller passes `.{}` (`src/mcp/stdio.zig`, `src/lsp/client.zig`) | R6 | `std.posix`, `std.os.linux` / `std.c` |
| callers | `src/tools/shell_tool.zig`, `src/tools/shell_jobs.zig` | R7 | `shared.process` |
| docs | `docs/permissions.md`, `docs/ui.md`, `docs/agents.md`, `docs/workflows.md` (git floor) | R7, R8, R10, R25 | — |
| last used | `src/session/store.zig` (`newest` built on `list`, limit 1) | R8 | — |
| discard | `src/session/store.zig` (`discard(project_root, id)`), `src/runtime/conversation.zig`, `src/ui/run.zig` (`runTurn`), `src/cli/ask_cmd.zig` | R9 | — |
| model order | `src/ui/load.zig`, `src/cli/ask_cmd.zig` | R10 | `subagent.choose` |
| Ctrl-O cap | `src/ui/app.zig` (`output`), `src/ui/run.zig` (`readOutput`) | R11 | `wrap` |
| trust arrows | `src/ui/app.zig` (`listKey`) | R12 | — |
| title wrap | `src/ui/picker.zig` (`rows`), `src/ui/extension_test.zig` | R13 | `wrap` |
| quota mid-stream | `src/gateway/protocols/openai_chat.zig`, `src/gateway/event.zig` (`Failure.quota: bool = false`), `src/gateway/stream.zig` (`decoderFailure`) | R14 | `recovery.quota_codes` |
| Google invalidate | `src/auth/google_cloud.zig`, `src/auth/credentials.zig` | R15 | — |
| real patterns | `src/permissions/types.zig` (`Rule.real_pattern: ?[]const u8 = null`), new `permissions.resolveRules` (in a new `src/permissions/resolve.zig`, exported by `permissions.zig`), `src/runtime/runtime.zig` (user and project rules), `src/subagent/discover.zig` (agent rules), `src/permissions/patterns.zig` (`ofPath`) | R16 | `std.Io.Dir` |
| lock open | `src/shared/regular_file.zig` (`openLock`), `src/permissions/store.zig`, `src/auth/store.zig`, `src/hooks/trust.zig` | R17 | — |
| cancelled charges | `src/compactor/run.zig`, `src/agent/compact.zig` | R18 | — |
| skill load | `src/skills/discover.zig` (`Skill.inside: ?[]const u8`, the real project root for project skills) | R19 | — |
| Stop after cancel | `src/agent/hooks_glue.zig` | R20 | — |
| MCP | `src/mcp/manager.zig` (`destroy_wait_ms = 5000`), `src/shared/jsonrpc.zig` (`badIdRequest(a, bytes) bool`), `src/mcp/client.zig` (`deliver`), `src/mcp/jsonrpc.zig` (fuzz target calls it) | R21, R22 | — |
| worktree link | `src/shared/paths.zig` (`parseGitFile`, `worktreeMain`), fuzz target | R23 | — |
| entry order | `src/vcs/worktrees.zig` | R24 | — |
| `--` | `src/vcs/repo.zig` | R25 | — |
| agents folder | `src/subagent/discover.zig` | R26 | — |
| task ids | `src/tools/tool.zig` (`Spawner.beginReplyFn`, `Spawner.beginReply`), `src/agent/loop.zig` (`runBatch` calls it), `src/subagent/runner.zig` (`Pending.reply: u32`, `has`/`take`/`finished`) | R27 | — |
| capped | `src/agent/loop.zig` | R28 | — |
| ACP | `src/session/store.zig` (`Meta.acp_turn: u64 = 0`), `src/runtime/conversation.zig` (`recorded_acp_turn`, `recordTurn(n)` beside `recordChoice`), `src/acp/sessions.zig`, `src/acp/dispatch.zig` | R29–R31 | — |
| LSP | `src/lsp/client.zig`, `src/lsp/manager.zig`, `src/runtime/runtime.zig` (`leaked`), `src/ui/run.zig`, `src/cli/ask_cmd.zig`, `src/cli/workflow_cmd.zig`, `src/acp/sessions.zig` | R32, R33 | — |
| guard | `src/workflow/red_diff.zig`, `src/workflow/tdd_steps.zig` | R34 | — |

### The new-session spawn (R6)

`std.process.spawn` cannot call `setsid`, so `shared/spawn.zig` does the fork itself. One path for macOS and Linux. Signal handlers matter here: cx installs handlers for INT, TERM and HUP (`src/cli/signals.zig:13,30`) and, in the UI, for the stop signals and WINCH (`src/ui/tty.zig:76-79`). The cancel handlers lead to `process.endNow`, which kills every group in `groups`. Std's fork path resets none of them, and until `setsid` the child is still in cx's foreground group, so a Ctrl-C there must not run cx's handler in the child.

1. Before the fork, in the parent: build the `argv` and `envp` arrays (null-terminated, from the `Environ.Map` with `AI_AGENT=cx`), copy `PATH` from `options.environ_map` (else std's `default_PATH`; the process environment std keeps inside `Io.Threaded` is not reachable, and the only `new_session` callers pass an absolute shell path), open `/dev/null` when a stream is `.ignore`, make the stdio pipes and an error pipe, all close-on-exec. Nothing is allocated after the fork. Then block every signal on the calling thread (`SIG_BLOCK` of the full set, saving the old mask: `std.os.linux.sigprocmask` on Linux, where it is per thread and libc is not linked, and `std.c.pthread_sigmask` on macOS, where `sigprocmask` in a threaded process is unspecified; the same calls restore it).
2. `fork()`. In the parent, restore the saved mask right after `fork` returns, in both the success and the error case.
3. In the child, only async-signal-safe calls, in this order: set every catchable signal from 1 to NSIG-1 (not KILL or STOP) to `SIG_DFL` with `sigaction`; set the signal mask to empty; `setsid()`; change folder for `Child.Cwd` (`chdir` for `.path`, `fchdir` for `.dir`, nothing for `.inherit`); `dup2` the stdio (`.pipe`, `.ignore`, `.file`; `.inherit` leaves it; `.close` closes it); `execve`. `argv[0]` follows std's `.detect` rule: with a `/` it is used as a path; otherwise the child searches `PATH` itself with a stack buffer of `PATH_MAX` and no allocation, keeping `EACCES` over `ENOENT`/`ENOTDIR` as std's `posixExec` (`Io/Threaded.zig:17364-17414`) does. On any failure the child writes the errno (a `u32`) and a step code (`setsid`, `chdir`, `dup2`, `execve`) to the error pipe and calls `_exit(127)`.
4. In the parent: close the child's pipe ends and the error pipe's write end, then read the error pipe until end of file. Bytes mean the start failed: reap the child and return the error. An `execve` errno maps through the same switch as std's `posixExecveat` (`Io/Threaded.zig:17417`: `ENOENT` → `FileNotFound`, `EACCES` → `AccessDenied`, `EPERM` → `PermissionDenied`, `ENOEXEC`/`EINVAL` → `InvalidExe`, `E2BIG`/`ENOMEM` → `SystemResources`, and the rest of that switch); a `chdir` errno maps as std's child does; an unknown errno is `Unexpected`. End of file means `execve` succeeded: the child is in its own session and group.
5. The result is a full `std.process.Child` value: `id`, `thread_handle = {}`, `stdin`, `stdout`, `stderr`, `resource_usage_statistics = .{}` and `request_resource_usage_statistics = false`. So `Command` and its users are unchanged.

`Command.spawn(io, options, extra)` reserves the `groups` place before the fork and stores the pid after step 4, as it does now. With `extra.new_session` false it calls `std.process.spawn` as today. `setsid` makes the pid the group id, so `killGroup(pid)` and the table keep working.

A fork in a threaded process is safe here because the child makes only system calls before `execve`. It uses `fork`, not `vfork`, so the parent's stack is never shared. On Linux std already forks; on macOS std uses `posix_spawn`, and `POSIX_SPAWN_SETSID` would also work, but one fork path for both keeps the code and its tests the same.

### Ctrl-O cap (R11)

| What | Limit |
|---|---|
| bytes read from a stored output | 256 KiB |
| bytes given to `wrap` | 256 KiB |
| rows printed | 2,000 |

The cut is at a UTF-8 boundary, before sanitising.

### Lock open (R17)

`openLock` uses `posix.openat` with `CREAT`, `RDONLY`, `NOFOLLOW`, `NONBLOCK`, `CLOEXEC`, `NOCTTY` and mode 0600, then `fstat`. `flock` works on a read-only descriptor on macOS and Linux. A FIFO opened read-only with `O_NONBLOCK` returns at once, and `fstat` then refuses it.

### Real patterns (R16)

The "literal prefix" is the components before the first one with `*`, `?`, `[` or `\`. A pattern with a glob in its first component has no second form. Resolving uses `realPathFileAbsoluteAlloc`, walking up past parts that do not exist; another error gives no second form. Config parsing (`src/config/load.zig:108-109`) stays pure: the rules it gives are borrowed, so `resolveRules` returns new copies in the runtime's `permissions_arena` (agent rules: in the agent set's arena). Both callers run after first paint: the UI starts the runtime and finds agents on its `Load` task. At most one `realpath` per part of an absolute pattern's literal prefix; rule counts are capped by config already (`config.agent_rules.max_rules` for agents).

### Compaction charges (R18)

`Outcome.cancelled` becomes `cancelled: []const Charge`. The early return before any request gives an empty slice. `compact.zig` calls `charge(t, result, charges)` and then sets `status = .cancelled`.

### Task ids (R27)

The runner sees the loop only through `tools.Spawner` (`src/tools/tool.zig:36-51`). `runBatch` calls the new optional `beginReplyFn` once per reply before any `prepareFn`; the runner then adds 1 to its reply number under its mutex. `Pending` records the number at `prepare`. `has`, `take` and `finished` skip entries of other replies. `deinit` still closes every entry that was never taken. A Spawner with no `beginReplyFn` keeps one reply number for the whole turn, as today.

### Startup timer accuracy (R4)

A shell loop cannot time a 5 ms budget on both systems. macOS `date` has no sub-second field, macOS's `/bin/bash` 3.2 has no `EPOCHREALTIME`, and a `date` or `perl` per sample costs about as much as the budget. The Zig program starts the binary with no shell in between, as `hyperfine -N` does, and reads a monotonic clock with nanosecond resolution. Its overhead is the same `posix_spawn` or fork and `wait` that hyperfine pays. It needs no download: `zig build` compiles it from std.

### Limits

| What | Limit |
|---|---|
| `destroyConn` wait | 5,000 ms |
| guard lines per file | 262,144 |
| guard cancel check | every 4,096 lines or start positions |
| Ctrl-O | 256 KiB wrapped, 2,000 rows printed |
| picker title | `max_rows - 1` rows |
| bench runs | 10 warm-up and 50 timed per command |

### Errors and edge cases

- R6: a child that cannot `execve` exits 127, and the parent maps its errno as step 4 says. Running out of `groups` places is checked before the fork. `fork` failing (`EAGAIN`, `ENOMEM`) gives `SystemResources`, as std does.
- R9: deleting the session folder can fail (for example, the disk is read-only). Then the empty session stays and a gray note says so. It is never an error for the turn.
- R14: the message shown is the provider's `message`, redacted, as today.
- R22: a request with an odd id that is over `max_id_bytes` is dropped, as today.
- R23: a `.git` file of 4 KiB or more, or a `gitdir` file that is not a regular file, gives null as today.
- R33: ending the process instead of freeing is what MCP's leak already does; the session log is synced before.

## Acceptance Criteria

- R1 → `zig build test -Dtest-filter="R17: shutdown ends every server"` passes; the test has no `stdin_closed` count; `stdio_test.zig`'s R17 test still asserts `stdin_closed` with `waitLog`.
- R2 → `for i in $(seq 20); do CX_BIN=$PWD/zig-out/bin/cx zig build e2e -Dtest-filter="R27: /clear forgets" || exit 1; done` passes 20 times in a row on macOS arm64; the test calls `idle(t)` and `settle()` after `t.see("new session")`.
- R3 → The R11 Esc test uses `waitCount` and `waitForSessionLogCount`; it passes 20 runs in a row with `-Dtest-filter`; harness unit checks: `waitCount` returns when the count is reached and fails with a screen dump after `wait_ms`.
- R4 → `CX_BENCH_TIMER=zig scripts/bench-startup.sh zig-out/bin/cx` after `task build:release` prints the timer used and two `median` lines, and exits 0. A self-test `scripts/tests/bench_selftest.sh` (run by `task bench`) uses `CX_BENCH_TIMER=zig`: a script that sleeps 20 ms gives exit 1 (after the one retry); a script that exits 3 gives exit 2 with no retry. `zig build bench-startup` alone runs nothing and leaves `zig-out/bin/cx-bench-startup`. `grep -c /tmp/cx-bench.json scripts/bench-startup.sh` is 0.
- R5 → On macOS arm64 after the last code commit, `task bench` prints the size, no growth warning, and passes; `cat scripts/size-baseline.txt` equals `wc -c < zig-out/bin/cx`.
- R6 → `shared/process` tests (in a new `src/shared/spawn_test.zig` if `process.zig` would pass 1,400 lines): with `new_session`, a child that writes `$$` to a file and sleeps has `getsid(pid) == pid` and `getpgid(pid) == pid`; `AI_AGENT=cx` is in its environment; `signal(.TERM)` ends a grandchild in its group; a run that times out and a cancelled run end the group; a child that runs `/bin/sh -c 'kill -INT $$'` ends by SIGINT, also while the test process has a handler installed for INT and INT blocked in its own mask (default dispositions and an empty mask in the child); a missing program gives `error.FileNotFound` and a non-executable file `error.AccessDenied`, as without the option; a `.dir` cwd and a `.path` cwd both apply; the `groups` table full → `error.TooManyCommands` with no fork; the test thread's signal mask is the same after `spawn` as before; without `new_session`, `getsid(pid)` is the parent's.
- R7 → e2e in the pty harness (cx has the pty as its controlling terminal). The probe is `( : </dev/tty ) 2>/dev/null && echo opened || echo no-tty`: the failed redirection ends only the subshell, so it prints one word in dash (Ubuntu's `/bin/sh`, which exits a non-interactive shell when a redirection on the special built-in `exec` fails, so `exec 3</dev/tty` cannot be used) and in bash (macOS's `/bin/sh`). Checked with `dash -c` on a missing file: it prints `no-tty` and exits 0. The `shell` tool runs the probe and the card shows `no-tty`, not `opened`; a background job runs it with its output in its log, which has `no-tty`. A `UserPromptSubmit` hook that runs the probe into a file writes `opened` (hooks unchanged). A docs test greps `docs/permissions.md` for "no terminal", `sudo` and "hooks".
- R8 → `store.zig` test: session A created, then B, then A's meta updated later; `newest` gives A. `conversation.zig` test: `.newest` opens A. A child with a later `updated_ms` is skipped. e2e: `cx -c` after using the older session continues it. The docs test greps `docs/ui.md` for "used last".
- R9 → e2e (UI): a `UserPromptSubmit` hook that blocks the first message leaves no folder under the project's `sessions/`; the next message makes a new session that `cx -c` finds. `cx ask` with the same hook exits 2 and leaves no session folder. A block in a resumed session leaves its folder and meta unchanged.
- R10 → `load.zig` tests: resume with `--agent X` (X has `model: m2`, session recorded `m1`) starts on `m2`; with `--model m3` starts on `m3`; without `--agent` starts on `m1`; `--agent` naming a refused agent starts on `m1`. `ask_cmd.zig` tests: the first three cases give the same models; a refused `--agent` exits 1 before any session opens, as today (`src/cli/ask_cmd.zig:245-251`). The docs test greps `docs/agents.md` for the new order.
- R11 → `app.zig` test: a 100,000-line output of 8 MiB wraps only its first 256 KiB, prints 2,000 rows, then `only the first 2000 rows are shown; <n> more rows` with `<n>` = the wrapped rows of the 256 KiB minus 2,000, then the bytes note; a short output prints all its rows and no note. `run.zig` test: `readOutput` of a 1 MiB blob reads 256 KiB and notes the bytes left out.
- R12 → `app.zig` test: trust question seen, Down, Enter 10 ms later → no answer and `early_at` moved; Enter after `guard_ms` → answers the row now chosen.
- R13 → `picker.zig` test: a 61-column title at width 40 gives 2 title rows with every word and the items after them; with `max_rows = 3` the list keeps 1 row. `extension_test.zig` checks the whole `trust_title` at width 40 instead of `[0..50]`.
- R14 → `openai_chat.zig` test: a payload `{"error":{"message":"m","code":"insufficient_quota"}}` emits a failure with `quota = true`; `stream.zig` test: that failure makes one attempt, no retry, kind `client_error`, status 429; a plain error payload is still retried as a server error. The `openai_chat_decode` fuzz target runs the new fields.
- R15 → `google_cloud.zig` tests: cache token A; `invalidate("B")` → `bearer` returns A with no refresh; `invalidate("A")` → `bearer` refreshes; `invalidate("")` → no refresh; `invalidate("A")`, then a refresh to C before the next `bearer` → that `bearer` returns C with no second refresh. `credentials.zig` test passes the token through.
- R16 → `resolve.zig` and `patterns.zig` tests with a symlink in the test's temp dir to a real folder: deny `<link>/x` matches a target whose given and real path are `<real>/x`; deny `<real>/x` matches `<link>/x`; allow `<link>/*` does not allow `<real>/y` (an allow over a repository symlink falls through to the mode, while a deny over the same link covers the target); a pattern whose prefix does not exist yet gets the real spelling of its nearest existing folder; glob characters in a real folder's name are escaped; a glob in the first component gets none. A `decide.zig` test: an agent's deny rule `<link>/x` denies an edit of `<real>/x`. A `subagent/discover.zig` test: an agent file whose rules name `<link>/x` gives a rule with `real_pattern` set. The `permission_patterns` fuzz target sets `real_pattern`.
- R17 → `regular_file.zig` test: `openLock` on a FIFO returns `error.NotRegularFile` within 100 ms; on a symlink returns an error; creates a missing file with mode 0600. `permissions/store.zig`, `auth/store.zig`, `hooks/trust.zig` tests: a FIFO lock gives an error, not a hang.
- R18 → `agent/compact.zig` test: a compaction cancelled after its first request leaves the request's charge in `result` and the ledger; replaying the session counts it once.
- R19 → `discover.zig` test: a project skill found inside the root, then its `SKILL.md` replaced by a symlink to a file outside the root; `load` gives `.failed` with the message. A user skill linked outside still loads.
- R20 → `hooks_glue` test: a Stop hook that blocks after the test sets the cancel flag (the hook waits for a file the test writes after setting it); `stopContinues` returns false and history and log hold no hook-feedback message.
- R21 → `manager_test.zig`: a connection with a call that never ends; `destroyConn` returns within 6,000 ms, `leaked()` is true, the server's group is gone, and the stuck call then returns without touching freed memory (the test allocator for the manager is a separate one the test does not check for leaks, as R33's ACP test does).
- R22 → `client_test.zig`: a server request with `"id":1.5` gets the -32600 answer with `"id":null` in the outbox and the server stays ready; with `"id":true` the same; a non-JSON line still fails it. The `mcp_messages` fuzz target calls `badIdRequest`.
- R23 → `paths.zig` tests run git with `HOME` set to the test's temp dir, `GIT_CONFIG_NOSYSTEM=1` and `GIT_CONFIG_GLOBAL=/dev/null`, as `src/vcs/testing.zig` does: a linked worktree made by `git worktree add` gives its main folder; a forged `.git` file naming `/usr/.git/worktrees/x` gives null; a `gitdir` file that names another worktree gives null; a bare repository gives `<common>`. `worktree_gitdir` is in `tests/fuzz/targets.json` with a seed corpus, and `scripts/check-fuzz-registry.py` passes.
- R24 → `worktrees.zig` test: two entries, one matching by real path and one by bytes, created in both orders; `entryOf` returns the byte match each time.
- R25 → `repo.zig` tests (git isolated as in R23): a repository with a branch `refs/heads/-x`; `diff`, `diffCached` and `redDiff` with base `-x` succeed and give the diff, and the `--stat` fallback over 1 MiB succeeds too; the argv of each has `--end-of-options` before the revisions and `--` last. The docs test greps `docs/workflows.md` for "2.24".
- R26 → `discover.zig` (subagent) test with `home = <tmp>/.cx` and `root = <tmp>`: one agent file gives one agent, no skip and a file count of 1.
- R27 → `runner.zig` tests: id `t1` in reply 1 runs; `t1` again in reply 2 runs; two `t1` in one reply → the second gets `same_id_text`; a `t1` prepared in reply 1 that the registry refused before it ran is not taken by reply 2's `t1`, which runs its own child. A `loop.zig` test checks `beginReplyFn` is called once per `runBatch`, before the first `prepareFn`.
- R28 → `loop.zig` test: final step, reply cut off with a tool call → `result.capped` is true and the call gets the cut-off failure text; a child's report says `step limit`.
- R29 → `acp` test: 3 prompts (turns 1–3), then `/compact` (turn 4, lowers the user-turn count), then a new server process, `session/load`, a prompt → its turn id is 5; `meta.json` has `"acp_turn":5`. A blocked prompt and a prompt cancelled while servers start each advance `acp_turn`.
- R30 → `acp` test with `max_sessions` idle sessions open: `session/load` of an unknown valid id returns -32002, all sessions stay open, and no new project runtime exists.
- R31 → `dispatch.zig` test: cancel the drain task while a turn runs with two more prompts in line; all three get `cancelled` stop answers, the drain future ends, and the cancel is still pending on the task.
- R32 → `lsp/client.zig` test with `fake_lsp` and a deadline that passes during the eviction `didClose`: `give` returns null, no `didOpen` is sent, the book no longer has the file, and the server is not killed.
- R33 → `lsp/manager.zig` tests: a call that holds a client past `release_wait_ms` makes `leaked()` true after `shutdown`; filling all orphan places makes it true; `runtime.zig` test: `Runtime.leaked()` is true when either manager is. `ask_test.zig`: the `mcp_leaked` flag is set when only the LSP manager leaked. ACP test: the leaking project's runtime is made with its own `std.heap.ArenaAllocator` over `std.heap.page_allocator`, which the test frees at its end; `Project.close` on it calls no `rt.deinit`, and `std.testing.allocator` reports no leak.
- R34 → `red_diff.zig` tests: a file of 262,145 one-character lines counts as changed; a guard over a large file with the cancel flag set returns cancelled within 100 ms; `tdd` engine test: a cancel during the guard gives CANCELLED. The `workflow_red_diff` fuzz target still runs.

## Risks

- **The fork path is new code on the hottest process path.** A mistake breaks every shell call. Mitigation: only the `shell` tool and background jobs use it; every other spawn keeps `std.process.spawn`. R6's tests run on all three CI targets, and the e2e suite runs the shell tool through it.
- **Users lose interactive commands.** `sudo`, `ssh` with a password and editors stop working from the model's shell. Hooks and workflow checks keep the terminal. This is the decision (D4). Mitigation: they fail fast with the system's message, and `docs/permissions.md` says why and what to use instead.
- **`fork` in a threaded process on macOS.** Only system calls run in the child before `execve`, so no lock held by another thread is touched. Signals are blocked in the parent from before `fork` until it returns, so the child cannot run a cx handler before it resets every disposition to the default and empties its mask.
- **`-c` changes meaning (D1).** A user who relied on "created last" gets the session used last. Mitigation: the docs say it, and it matches `/resume`'s order.
- **The model order changes (D2).** A resumed session with `--agent` may switch model. That is the decision; `--model` still wins.
- **F2's cause is not proven.** The idle wait closes the only gap found by reading. Mitigation: the 20-run loop is the acceptance; if it fails, the harness's screen dump shows which wait failed, and the plan's task for R2 stays open until it passes.
- **Git older than 2.24** (R25) fails `git diff` with an unknown option. Git 2.24 is from November 2019; Ubuntu 24.04 and current macOS ship far newer. The floor is in `docs/workflows.md`.
- **The bench fallback measures slightly differently from hyperfine.** Both start the binary without a shell and time start-to-exit, so medians agree within a fraction of a millisecond. CI keeps hyperfine.
- **Leaking instead of freeing (R21, R33)** keeps memory and threads until the process ends. Both happen only when a server or a write is stuck, and the process then ends without `deinit`.
- **Files near 1,500 lines.** `app.zig`, `stream.zig` and `process.zig` grow. Mitigation: the spawn code goes into `spawn.zig`; R11–R14 add a few lines each; `scripts/check-file-size.sh` runs in `task lint`.

