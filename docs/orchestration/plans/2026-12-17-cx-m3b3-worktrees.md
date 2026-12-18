# cx M3b Phase 3: Worktrees Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use orchestration:sdd (recommended) or orchestration:exec-plan to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** cx makes, lists and removes git worktrees of its own, `<main>/.worktrees/<name>` on branches `cx/<name>`, through a new `vcs` module that runs git only after auto mode's safety check, with git's program-starting settings turned off, a clean environment and caps. `cx worktree list | create [name] | remove <name> [--force]` gives the user these. A `task` call with `worktree: true` runs its child in a new worktree, which is the child's project. When the child leaves nothing there, the worktree and its branch go. Otherwise the result says where it is and what changed. This replaces today's refusal `worktrees are not supported yet`.

**Architecture:**
- `shared/git_env.zig` (new) holds what `shell_tool` and `vcs` share:
  - the git settings that `shell_tool` had (`settings`);
  - the filter that keeps only the user's own `GIT_*` variables (`clean`, `own`);
  - the linked-worktree `PATH` rule of `git_files.programPath` (`programPath`).
- `tools.git_files` gains `checkAt(arena, io, real_root)`, the safety check without a `Context`. `check` wraps it, and the `tools` front door exports `git_files`, so `cli` and `subagent` can hand `checkAt` to `vcs`.
- `vcs` (new module, front door `src/vcs/vcs.zig`, depends on `shared` only) has these files:
  - `names.zig`: R28's names and the suffix series;
  - `git.zig`: `Git`, which runs one git command per call (R30);
  - `porcelain.zig`: the `git worktree list --porcelain` parser and the fuzz target `git_worktree_list`;
  - `worktrees.zig`: `Worktrees`, with `open`, `create`, `list`, `find`, `changes`, `remove` and `exclude` (R29, R31);
  - `testing.zig`: temp repositories for tests.
- `cli/worktree_cmd.zig` (new) is `cx worktree`. `cli.zig` dispatches it, and `help.zig` lists it.
- `session.Meta` gains `worktree` and `worktree_path`. `Store.createChildIn` writes them.
- `agent.Turn.places` and `gate.Extra.places` let a child be judged and prompted with the worktree as its project, while it keeps the parent's `permissions.State`.
- `subagent/worktree_task.zig` (new) handles a task's worktree:
  - `start` makes one;
  - `reopen` checks a resumed task's;
  - `end` writes the result lines and removes a worktree the child left empty;
  - `drop` removes the worktree of a call that never ran.
- The `Runner` calls `worktree_task` from `prepare`, `run`, `finished` and `deinit`. `task_tool` no longer refuses `worktree: true`, and `resultText` gains the lines between `status:` and the blank line.

**Tech Stack:** Zig 0.17.1 std only, go-task v3, git (2.31 or later, for `--path-format=absolute`), the repository's e2e harness and fake provider.

**Spec:** `docs/orchestration/specs/2026-12-16-cx-m3b-agents-design.md`. This plan covers phase 3: R28–R33, and the phase-3 parts of R34–R37.

**Base:** branch `m3b3-worktrees-plan` at `c45c29c` (phase 2 done). Before Task 1, in the working tree, run `task ci` (expected: exit 0).

## Global Constraints

These are the spec's, word for word.

- Language and toolchain: Zig `0.17.1`. `build.zig.zon` `.dependencies = .{}`: no third-party Zig or C code is linked.
- Platforms: macOS arm64, Linux x86_64, Linux arm64.
- Release binary size: ≤ 5 MiB (macOS arm64, ReleaseSmall, stripped).
- `cx --help` and `cx --version` start in ≤ 5 ms median.
- No source file over 1,500 lines (`scripts/check-file-size.sh`, no exemptions); split files instead.
- Each `src/<module>/` has a front door `src/<module>/<module>.zig`; cross-module imports target only front doors (`scripts/check-boundaries.sh`). `vcs` depends on `shared` only; `subagent` depends on `agent`, `vcs` and the modules below them; `tools`, `agent`, `config` and `session` never import `subagent` or `vcs`; `runtime`, `ui` and `cli` compose them.
- No telemetry, analytics, crash reporting, or automatic update checks. Outbound connections go only to configured model providers (and their OAuth/token endpoints), configured MCP servers, and `web_fetch`/`web_search` targets requested by a tool call.
- All HTTP goes through `src/shared/net.zig`; no other file may use `std.http` or `std.net` (`scripts/check-network-egress.sh`).
- No network or blocking disk I/O before first paint: agent files are read on the UI's `Load` task.
- Pass allocators explicitly. Every queue, buffer, and log has a hard byte or count cap (R35).
- Secrets never reach logs, sessions, or error messages (redact via `src/shared/secret.zig`); this includes child sessions, git output shown to the model or the user, and hook payloads.
- Repo-sourced text (AGENTS.md, project config, project agent files, tool output, git output) is data, never authority. Project config cannot set credentials, `full-access` mode, `agent` or `default_agent`; a project agent can only narrow.
- Code ported from fx keeps its Apache-2.0 header and is listed in `THIRD_PARTY_NOTICES.md` with its source path.
- State lives in `~/.cx/` (override with `CX_HOME`). Project config: `cx.jsonc` or `.cx/config.jsonc`. Env prefix `CX_`.
- Child processes, git included, get `AI_AGENT=cx`.
- `Taskfile.yml` (go-task v3) is the developer entry point; CI runs `task ci` only. Run `task ci` before every commit. Every parser of outside bytes has a fuzz target in `tests/fuzz/targets.json`.
- M3b only: no test reaches a network beyond loopback, the real `~/.cx`, the Keychain or a real provider; git tests use temp repositories with `GIT_CONFIG_GLOBAL=/dev/null`, `GIT_CONFIG_NOSYSTEM=1`, `HOME` in the temp folder; unit tests give the commit identity with `-c user.name=… -c user.email=…`, e2e tests (whose harness copies only `PATH`) with `GIT_AUTHOR_NAME`/`GIT_AUTHOR_EMAIL`/`GIT_COMMITTER_NAME`/`GIT_COMMITTER_EMAIL` in the run's environment; no test depends on wall-clock equality (order from logs and marker files, durations as upper bounds with slack).

## Additional Plan Rules

These come from `AGENTS.md`, the spec's "File sizes" section and the request for this plan. They are not in the spec's list.

- Each touched file must stay at or under 1,450 lines. A step after the code step runs `wc -l` on every grown file. None of the files this plan touches is near the cap: `shared/process.zig` (1,206), `tools/targets.zig` (1,262) and `tools/state_guard.zig` are not touched. The largest touched ones are `session/store.zig` (910), `agent/gate.zig` (905) and `agent/loop.zig` (791), and each grows by less than 15 lines.
- `vcs` imports only `../shared/shared.zig` (and, in tests, `fuzz_seed`). The safety check reaches it as a function pointer (`SafeCheck`) from `cli` and `subagent`.
- Every git command in a test runs in a temp repository made by `vcs.testing.TestRepo` (unit tests) or by the e2e helper `gitRepo` (end-to-end tests). Both set `GIT_CONFIG_GLOBAL=/dev/null`, `GIT_CONFIG_NOSYSTEM=1` and `HOME` in the temp folder. Unit tests commit with `-c user.name=a -c user.email=a@example.invalid`. E2e tests set `GIT_AUTHOR_*` and `GIT_COMMITTER_*` in the run's environment. The temp folders of `std.testing.tmpDir` and of the e2e harness are inside this checkout: a test that needs a folder outside every repository makes one in `/tmp`, and skips when that `/tmp` has a `.git` above it.
- Tests never use the network beyond loopback, the real Keychain, the real `~/.cx`, or real providers:
  - `CX_HOME` and `HOME` are temp folders, and `CX_NO_KEYCHAIN=1`.
  - Every test uses the fake provider. Never run `task smoke`.
- No code that can run on a cancellable task swallows `error.Canceled`. Where cx must go on after one (a refusal from `prepare`, best-effort removal in `finished` and `deinit`), it calls `io.recancel()`. A child's result after a cancel sets `Context.task_canceled`, as phase 2 does.
- Text from git that cx shows goes through `shared.sanitize`: failure reasons through `visible` (after redaction), status lines in a task's result through `line`, paths printed by `cx worktree` through `visible`. Names that a user or model gives become R28 names before they reach git, a folder or a branch.
- The new fuzz target is `git_worktree_list`, for `git worktree list --porcelain` output.
- Phase-1 and phase-2 follow-ups (`m3b1-follow-ups`, `m3b2-follow-ups`) are not fixed here.

## Spec Coverage

| Requirement | Task(s) |
|---|---|
| R28 names: lowercase, `a-z0-9-`, joined and trimmed dashes, 40 characters, `task`; `-2` … `-50` within 40; taken by folder (any form) or branch; `no free worktree name: …` | 2 (`names.zig`), 5 (`freeName`, the collision series and the 51st), 6 (`create` without a name), 8 (a task's name from its description) |
| R29 `<main>/.worktrees/<name>` with `<main>` from `--git-common-dir`, also inside a worktree; `git worktree add -b cx/<name> <dir> HEAD` from the folder cx runs in; `/.worktrees/` in `info/exclude` once, never `.gitignore`; others in `.worktrees` untouched; `cx-base`; the no-commit error | 5, 6 (e2e from inside `.worktrees/x`, `cx-base`) |
| R30 the safety check first; settings on the command line; only the user's `GIT_CONFIG_*`; `GIT_TERMINAL_PROMPT=0`, `GIT_NO_LAZY_FETCH=1`, `GIT_OPTIONAL_LOCKS=0` for reads, `AI_AGENT=cx`; the clean `PATH`; 30 s; 1 MiB; the cancel flag; the failure text | 1 (`git_env`, `checkAt`), 3 (`Git`), 5 (hooks never run), 6 (`core.sshCommand` refused through the real check) |
| R31 `list` from the porcelain output, only `cx/*` directly in `.worktrees`, with `changes`, `clean` or `missing`; `changes` (files and commits from `cx-base`, else the no-other-branch rule); `remove` with its refusal, `--force`, a missing one's own entry, `branch -D` | 4 (parser), 5 |
| R32 `worktree: true`: a repository needed; made before the child; the child's root, cwd, prompt, hooks and places; removed when empty; the result lines, 50 files and `… N more`; the dirty-source warning; a resumed task in its recorded worktree, or the removed text; a failed removal's line | 7 (meta, `Turn.places`, `gate.Extra.places`), 8 (`worktree_task`, the runner), 9 (e2e) |
| R33 `cx worktree list`, `create [name]`, `remove <name> [--force]`; the outputs; `cx: not in a git repository`; `cx: <message>`; the usage | 6 |
| R34 (phase 3) a task whose worktree cannot be made, or whose recorded worktree is gone, gives a failed result and the parent's turn goes on | 8 |
| R35 (phase 3) 50 changed files in a result; git output 1 MiB and 30 s per command; worktree names 40 characters and 50 tries | 2 (40, 50), 3 (1 MiB, 30 s), 5 (50 tries), 8 (50 files) |
| R36 (phase 3) the fuzz target `git_worktree_list` is registered | 4 |
| R37 (phase 3) `docs/agents.md` (worktrees, `cx worktree`, limits, residual risks), `docs/permissions.md` (a worktree child's places), `README.md`, the main spec's R38 pointer and its §11 M3 row | 9 |

**Order:** 1 `shared/git_env.zig` and `git_files.checkAt` · 2 the `vcs` module and its names · 3 the git runner · 4 the porcelain parser and its fuzz target · 5 `Worktrees` · 6 `cx worktree` · 7 a worktree's places for a turn, and the worktree in a child's meta · 8 `worktree: true` in the runner · 9 phase 3 end to end, and the docs

**Phases:** This plan is phase 3 of the spec. Phases 1 (agents for the primary conversation) and 2 (the `task` tool and its children) are done. After Task 6, `cx worktree` works. After Task 8, `worktree: true` works in the UI and in `cx ask`.

## How to Read the Steps

- The code is written against `c45c29c`, and every block is complete:
  - If the compiler rejects a spelling (a missing `const` alias, the exact name of a `std` function, or an error that a `switch` names but that the error set lacks), fix that spelling in place and keep the behaviour.
  - If a fix would change behaviour or a test's expectation, stop and ask.
- "Replace" blocks give the exact text to find, then the text that takes its place. If a block occurs more than once, the step says so and replaces every occurrence.
- "Create `X`" gives the whole file. "Add to the end of `X`" appends after the last line.
- Files in `tests/fuzz/corpus/` are binary: a 4-byte little-endian length, then the bytes. The given command writes them.
- Never run the tests with the real `~/.cx`, and never run `task smoke`.
- A filtered run is `zig build test -Dtest-filter="<part of a test name>" --summary all`. The end-to-end tests need the binary: `zig build && task test:e2e`.
- Every task ends with `task ci` exiting 0 (6 to 15 minutes), then its commit. Commit messages end with the line `Claude-Session: https://claude.ai/code/session_013kg9L3isTJdk8x68gw6yuv`.

## Decisions Taken Where the Spec Is Open

⚠️ marks a decision where the spec is unclear, or where the code makes the spec's wording impractical. Each one gives its reasoning.

- ⚠️ R30: **the safety check has no environment argument.** `SafeCheck` is the spec's `*const fn (arena, io, real_root) error{OutOfMemory, Canceled}!?[]const u8`. `git_files.find` and its helpers use only the arena and `io` of their `Context`, so they take those two directly, and `check(ctx, …)` wraps `checkAt`. The `tools` front door exports `git_files`, which until now was imported only by its own module.
- ⚠️ R30: **`shared/git_env.zig` holds a little more than the spec lists.** The spec moves `settings` and `programPath` there. The filter for `GIT_*` variables, which `shell_tool.gitEnv` has inline, moves too (`own`, `clean`), because `vcs` needs exactly the same filter. `shared.paths.below` becomes `pub` so that `git_env.programPath` keeps `git_files.programPath`'s rule without importing `permissions`. `shell_tool` and `git_files` keep their behaviour, and their tests do not change.
- ⚠️ R30: **cx finds `git` itself, through the clean `PATH`.** `std.process.spawn` resolves `argv[0]` through cx's own `PATH`, not through the child's environment. `vcs` therefore walks the clean `PATH` (the one the command gets) for an executable `git` file, as `mcp/stdio.zig`'s `resolveCommand` does, and runs that absolute path. When none is found: `git was not found in PATH`. Tests put a fake `git` in front this way.
- ⚠️ R30: **`shared.process.runSplit`, not `run`.** The failure text needs stderr's first line apart from stdout. `runSplit` keeps up to 1 MiB of stdout (the spec's output cap; past it, `git <sub> wrote more than 1 MiB`) and 64 KiB of stderr. Neither cap kills git.
- ⚠️ R30: **texts the spec does not give.**
  - The timeout text names the `Git`'s own timeout in seconds. That is 30 by default, so the text is `git <sub> took longer than 30 s`. A test lowers the timeout to 1 s and expects `1 s`.
  - A failure with an empty stderr gives `git <sub> failed: exit status <n>`.
  - A command stopped by a signal gives `git <sub> failed: it was stopped by a signal`.
  - A command that cannot start gives `git <sub> could not start: <error>`.
  - A command stopped by the cancel flag gives `git <sub> was cancelled`.
- ⚠️ R30: **errors.** `vcs.Error` is `error{OutOfMemory, Canceled, Failed, NotARepository}`. The text of `Failed` and `NotARepository` is in `Git.why`, in the arena of the failing call. `Canceled` means only a cancel of the task (`std.Io`). The cancel flag gives `Failed` with the text above, so `recancel` is never called for a cancel that `std.Io` did not deliver.
- ⚠️ R30: **where each command runs.** The safety check runs on each command's own folder:
  - in the folder cx runs in: `rev-parse --git-common-dir`, `rev-parse --verify -q HEAD`, `status` (the dirty check) and `worktree add`. These are about that folder's `HEAD` and changes.
  - in the main folder: `check-ignore`, `for-each-ref`, `worktree list`, `rev-list`, `worktree remove` and `branch -D`.
  - in the worktree: its own `status`.
- ⚠️ R30: **the secrets that git's failure texts hide come from the caller.** `vcs` cannot reach the gateway, so `Git.secrets` is a list. The runner fills it with `gateway.secrets.known` for the parent's and the child's models. `cx worktree` loads no credentials and passes an empty list. Its git runs with no provider secret in its arguments, and git's first stderr line has none to show. Loading them would touch the Keychain on every `cx worktree` run. (Settled with the user: no credentials.)
- ⚠️ R29, R32: **a task's worktree is made in `prepare`, before its session, not after its slot.** (Settled with the user; this deviates from the spec's flow, which puts `[worktree create]` after `slot (≤ 4)`.) Phase 2 made the child's session in `prepare`, on the parent's task, in call order. Making the worktree there too has three benefits:
  - two calls never race for one name (`fix-auth` twice in one reply);
  - a failure is a refusal that leaves no empty session and takes no ticket;
  - the meta is written once, with the worktree in it.

  The cost: a task that waits for a slot has its worktree already. A call that then never runs gets its worktree removed when it is empty:
  - one cancelled before it started, in `run`, through `end`;
  - one the registry refused, in `finished`;
  - one never taken, in `deinit`.
- ⚠️ R29: **a `cx-base` that cannot be written does not fail `create`.** `changes` then counts with the spec's rule for a worktree without a base. The worktree is made at that point, and failing would leave it behind without a name in any result.
- ⚠️ R31: **a listed worktree's name is its folder's name.** An entry is kept only when:
  - its folder is directly in `<main>/.worktrees`;
  - the folder's name is made of R28's characters (1 to 40 of `a-z0-9-`);
  - its branch is `refs/heads/cx/` followed by that same name.

  A user's `git worktree add -b cx/other .worktrees/renamed` is therefore not cx's.
- ⚠️ R31: **the no-base rule is `git rev-list --count refs/heads/cx/<n> --not --exclude=cx/<n> --branches`.** This was tried with git 2.54: `--exclude=refs/heads/cx/<n>` did not leave the branch out of `--branches`, but `--exclude=cx/<n>` did.
- ⚠️ R31: **`changes` lists files with `--untracked-files=all`, so `N` counts files, not folders.** The dirty check of the folder cx runs in uses plain `--porcelain=v1`: there, any line is enough.
- ⚠️ R31: **removing a missing worktree without `--force` still counts its new commits.** Its files cannot be looked at, so they count 0. A missing worktree with commits that no other branch has keeps the refusal.
- ⚠️ R31: **the porcelain output is read without `-z`.** Ubuntu 22.04's git (2.34) lacks `worktree list -z`. A path with a line break in another worktree could look like more lines. Only entries that pass the R31 filter above are used, so such a line can at most hide a cx worktree from the list.
- ⚠️ R32: **places.**
  - `gate.Extra` gains `places`, and `policyWith` and `targets.collect` use it in place of `state.places`. `Turn` gains `places` (as the spec says), which `loop.judge` hands to the gate and which `prompt.build` uses.
  - The child keeps the parent's `permissions.State`, so approvals stay shared (R20), but it is judged with the worktree as the project: the main folder is outside it.
  - The child's `root` and `cwd` are the worktree, so its tools, instruction files and hooks' `cwd` follow.
  - Its session stays under the parent's project, where `childMeta` and `children` look.
- ⚠️ R32: **the warning names the parent's project root** (`Turn.root`), the folder cx runs in and the one whose `HEAD` and changes were looked at.
- ⚠️ R32: **removal after the child ignores the parent's cancel flag.** A cancelled child's empty worktree is removed too, within git's 30 s per command. A cancel of the call's own task (`std.Io`) during that leaves the worktree, with `worktree: <path> (not removed: the task was cancelled)`.
- ⚠️ R32: **a resumed task's worktree is checked with `Worktrees.find`.** No such cx worktree, a `missing` one, or one at another path gives `the worktree of task <id> was removed; start a new task`. A repository that is gone gives the same text. A resumed task without a recorded worktree runs in the project root, whatever `worktree` says.
- ⚠️ R32: **`task_tool.resultText` gains a `head` argument.** These are the lines between `status:`/`error:` and the blank line. The task card reads only `status` and `error`, so the new lines do not change it.
- ⚠️ R33: **the outside-a-repository case is a unit test of `worktree_cmd`, in a folder under `/tmp`.** The e2e temp folders are inside this checkout, so `cx worktree` there would find this checkout's `.git`. The e2e tests cover the usage text, and the commands in a real temp repository.
- ⚠️ R33: **`remove` takes `--force` only after the name.** A first argument that starts with `-` is not a name, for `create` and `remove`.
- ⚠️ R31: **`Worktrees` has `find` and a public `exclude` besides the spec's methods.** `find` gives one cx worktree without looking at its changes; the runner uses it for a resumed task. The runner's worktree code is in a new `subagent/worktree_task.zig`, so `runner.zig` grows only by its calls.
- ⚠️ R32: **the e2e tests read the result lines from the fake provider's log.** `cx ask` prints only the parent's final text; the parent's next request carries the task's result.
- ⚠️ R30, R32: **one worktree command at a time per runner.** `prepare` for a later call runs while earlier children run, and children end at the same time. A `git worktree remove` or `git branch -D` deletes folders under `.git` that another command's safety check may be walking, which would make that check refuse. `Runner.tree_mutex` is held around every `worktree_task.start`, `reopen`, `end` and `drop`. Git commands that a child runs itself through `shell` are not covered; they are the child's own.
- ⚠️ R32: **a new worktree goes again when `prepare` fails after making it** (its session cannot be created, or memory runs out), through `dropTree`, when nothing is in it.
- ⚠️ R30: **cx's git runs with `-c worktree.useRelativePaths=false` besides the shared settings.** A user's global `worktree.useRelativePaths=true` (git 2.48 and later) would make `git worktree add` write `extensions.relativeWorktrees`, which the safety check refuses, and relative `gitdir` files, which `Worktrees.entryOf` compares with absolute paths. The setting is `vcs`-only, so `shell_tool` does not change.
- ⚠️ R32 (final review I1): **a worktree has an identity, and a resumed task checks it.** Names and git's entry ids are reused once a worktree goes, so `create` writes 16 random bytes as hex to `cx-id` in the worktree's entry folder, next to `cx-base`. The child's meta records it (`worktree_id`). `reopen` takes the worktree only when its `cx-id` equals the recorded one; otherwise `the worktree of task <id> was removed; start a new task`, and the worktree there is left alone. A meta without the field (written before it existed) takes only a worktree without a `cx-id`, as before; a worktree with one was made later, so it is refused. A `cx-id` that cannot be written fails `create` (with the cleanup below), unlike `cx-base`.
- ⚠️ R29, R30 (final review I2): **a failed `create` removes what `git worktree add` made.** On any failure from the moment `worktree add` starts (an error, a cancel, the time running out, a signal, or a failure writing the entry's files), `create` runs cleanup git without the cancel flag: `git worktree remove -f -f <path>` when an entry names `<path>/.git` (twice `-f`: git locks a worktree while it makes it); if that fails, it deletes only that entry folder and that worktree folder, never a whole-repository prune; then `git branch -D cx/<name>` when the branch exists (the name was free before). It returns the original error and its text. The same holds in `start` when the worktree's places fail: its removal runs without the parent's cancel flag, as in `end` and `drop`.
- ⚠️ R29 (final review M3): **a `.worktrees` that is not a real folder is refused.** `create`, `freeName` and the list (so `list`, `find`, `changes` and `remove` too) `lstat` `<main>/.worktrees` first: absent or a folder is fine; a link (which git would follow, making worktrees wherever it points) or a file fails with `cx keeps its worktrees only in a real folder: .worktrees in the main folder is a link or a file`. This no longer relies on `git check-ignore` refusing a path beyond a link.
- R34: `prepare`'s refusals are phase 2's failed results, so a worktree that cannot be made never ends the parent's turn.

## Open Questions

None. The two earlier ones (credentials for `cx worktree`; the worktree made in `prepare`) are settled and recorded in Decisions.

---

### Task 1: `shared/git_env.zig` and `git_files.checkAt`

**Implements:** R30 (the git settings and the `PATH` rule that `shell_tool`, `git_files` and `vcs` share; the safety check without a `Context`)

**Files:**
- Create: `src/shared/git_env.zig`
- Modify: `src/shared/shared.zig`: export `git_env`, and import it in the test block
- Modify: `src/shared/paths.zig`: `below` becomes `pub`
- Modify: `src/tools/shell_tool.zig`: `git_settings` is removed; `gitEnv` uses `shared.git_env.clean` and `shared.git_env.settings`
- Modify: `src/tools/git_files.zig`: `check`, new `checkAt`, `programPath`, `find`, `ownFiles`, `read`, `resolve`
- Modify: `src/tools/tools.zig`: export `git_files`
- Test: `src/shared/git_env.zig`; the existing tests of `shell_tool.zig` and `git_files.zig` run unchanged

**Interfaces:**
- Consumes: `shared.paths.programPath(arena, io, path_value: ?[]const u8, real_root: []const u8, extra_excluded: []const []const u8) error{ OutOfMemory, Canceled }!?[]const u8`; `std.process.Environ.Map.clone(gpa)`, `.keys()`, `.swapRemove(key)`.
- Produces:
  - `shared.git_env.settings: [11][2][]const u8`;
  - `shared.git_env.own(name: []const u8) bool`;
  - `shared.git_env.clean(gpa, env: *const std.process.Environ.Map) error{OutOfMemory}!std.process.Environ.Map`;
  - `shared.git_env.programPath(arena, io, path_value: ?[]const u8, real_root: []const u8, git_dir: []const u8) error{ OutOfMemory, Canceled }!?[]const u8`;
  - `pub fn shared.paths.below(path: []const u8, folder: []const u8) bool`;
  - `tools.git_files.checkAt(arena: std.mem.Allocator, io: std.Io, real_root: []const u8) error{ OutOfMemory, Canceled }!?[]const u8`;
  - `tools.git_files` exported from `tools.zig`.

**Know this first:**
- `shell_tool.gitEnv` clones `ctx.env` and drops every `GIT_*` variable except `GIT_CONFIG_GLOBAL`, `GIT_CONFIG_SYSTEM`, `GIT_CONFIG_NOSYSTEM`, `GIT_CONFIG_COUNT`, `GIT_ATTR_NOSYSTEM`, `GIT_CONFIG_KEY_*` and `GIT_CONFIG_VALUE_*`. `clean` is that loop, unchanged.
- `git_files.programPath` used `permissions.patterns.below(git_dir, real_root) == null`. `paths.below` returns `false` in exactly those cases.
- `find` and its helpers read `ctx.arena` and `ctx.io` only.

- [ ] **Step 1: Write the failing test**

Create `src/shared/git_env.zig`:

```zig
//! The git settings and environment of the git that cx runs unasked: `vcs`'s own commands
//! (M3b R30) and `git` through the `shell` tool in auto mode (M2a R13). Here so that `vcs`, which
//! depends on `shared` only, uses the same ones as `tools`.
const std = @import("std");

test "M3b R30: only the user's own git variables stay" {
    const gpa = std.testing.allocator;
    var env: std.process.Environ.Map = .init(gpa);
    defer env.deinit();
    for ([_][2][]const u8{
        .{ "GIT_DIR", "/x" },
        .{ "GIT_EXEC_PATH", "/x" },
        .{ "GIT_SSH_COMMAND", "x" },
        .{ "GIT_CONFIG_GLOBAL", "/dev/null" },
        .{ "GIT_CONFIG_NOSYSTEM", "1" },
        .{ "GIT_CONFIG_COUNT", "1" },
        .{ "GIT_CONFIG_KEY_0", "a.b" },
        .{ "GIT_CONFIG_VALUE_0", "c" },
        .{ "HOME", "/h" },
    }) |v| try env.put(v[0], v[1]);
    var m = try clean(gpa, &env);
    defer m.deinit();
    for ([_][]const u8{ "GIT_DIR", "GIT_EXEC_PATH", "GIT_SSH_COMMAND" }) |k| try std.testing.expectEqual(null, m.get(k));
    for ([_][]const u8{ "GIT_CONFIG_GLOBAL", "GIT_CONFIG_NOSYSTEM", "GIT_CONFIG_COUNT", "GIT_CONFIG_KEY_0", "GIT_CONFIG_VALUE_0", "HOME" }) |k| try std.testing.expect(m.get(k) != null);
    try std.testing.expect(own("GIT_ATTR_NOSYSTEM") and !own("GIT_WORK_TREE"));
    try std.testing.expectEqual(@as(usize, 11), settings.len);
    try std.testing.expectEqualStrings("core.hooksPath", settings[2][0]);
    try std.testing.expectEqualStrings("/dev/null", settings[2][1]);
}

test "M3b R30: a linked worktree's PATH leaves out the main folder too" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{ "main/bin", "wt/bin", "other" }) |d| try tmp.dir.createDirPath(io, d);
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    const main = try std.fs.path.join(a, &.{ base, "main" });
    const wt = try std.fs.path.join(a, &.{ base, "wt" });
    const path = try std.fmt.allocPrint(a, "{s}/bin:{s}/bin:{s}/other:relative:", .{ main, wt, base });
    const other = try std.fs.path.join(a, &.{ base, "other" });
    // A linked worktree: its git folder is in the main folder's `.git/worktrees`.
    try std.testing.expectEqualStrings(other, (try programPath(a, io, path, wt, try std.fs.path.join(a, &.{ main, ".git/worktrees/wt" }))).?);
    // The main folder's own: only the project's entries go.
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(a, "{s}/bin:{s}", .{ wt, other }), (try programPath(a, io, path, main, try std.fs.path.join(a, &.{ main, ".git" }))).?);
    try std.testing.expectEqual(null, try programPath(a, io, try std.fmt.allocPrint(a, "{s}/bin", .{main}), main, try std.fs.path.join(a, &.{ main, ".git" })));
}
```

In `src/shared/shared.zig`, replace:

```zig
pub const regex = @import("regex.zig");
```

with:

```zig
pub const regex = @import("regex.zig");
pub const git_env = @import("git_env.zig");
```

and replace:

```zig
    _ = @import("regex.zig");
}
```

with:

```zig
    _ = @import("regex.zig");
    _ = @import("git_env.zig");
}
```

- [ ] **Step 2: Run the test to see it fail**

Run: `zig build test -Dtest-filter="M3b R30" --summary all`
Expected: FAIL to compile: `use of undeclared identifier 'clean'`.

- [ ] **Step 3: Write the code**

In `src/shared/git_env.zig`, replace:

```zig
const std = @import("std");

test "M3b R30: only the user's own git variables stay" {
```

with:

```zig
const std = @import("std");
const paths = @import("paths.zig");

/// The user's own settings count, so those are set here that would make git start a program that
/// the project has: its own one by a relative name, or one that the settings of a submodule name.
pub const settings = [_][2][]const u8{
    .{ "diff.autoRefreshIndex", "false" },
    .{ "core.fsmonitor", "false" },
    .{ "core.hooksPath", "/dev/null" },
    // These run git in a submodule, also in one that only a commit names.
    .{ "diff.submodule", "short" },
    .{ "status.submoduleSummary", "false" },
    // These start the programs for signatures, which nothing that runs unasked needs.
    .{ "log.showSignature", "false" },
    .{ "format.pretty", "medium" },
    // So does `branch.sort`, and a setting cannot clear that.
    .{ "gpg.program", "/dev/null" },
    .{ "gpg.openpgp.program", "/dev/null" },
    .{ "gpg.x509.program", "/dev/null" },
    .{ "gpg.ssh.program", "/dev/null" },
};

/// Whether the `GIT_*` variable `name` stands for the user's own settings files or settings: the
/// only ones that stay. The others choose other repositories, objects, settings, programs and
/// files to write to.
pub fn own(name: []const u8) bool {
    for ([_][]const u8{ "GIT_CONFIG_GLOBAL", "GIT_CONFIG_SYSTEM", "GIT_CONFIG_NOSYSTEM", "GIT_CONFIG_COUNT", "GIT_ATTR_NOSYSTEM" }) |x| {
        if (std.mem.eql(u8, name, x)) return true;
    }
    return std.mem.startsWith(u8, name, "GIT_CONFIG_KEY_") or std.mem.startsWith(u8, name, "GIT_CONFIG_VALUE_");
}

/// A copy of `env`, owned by `gpa`, without the `GIT_*` variables that are not `own`.
pub fn clean(gpa: std.mem.Allocator, env: *const std.process.Environ.Map) error{OutOfMemory}!std.process.Environ.Map {
    var m = try env.clone(gpa);
    errdefer m.deinit();
    for (env.keys()) |k| {
        if (std.mem.startsWith(u8, k, "GIT_") and !own(k)) _ = m.swapRemove(k);
    }
    return m;
}

/// PATH without the folders that are empty, relative or in the project at `real_root`: git looks for
/// other programs there, such as those of the user's filters. For a linked worktree, whose git
/// folder `git_dir` is elsewhere, also without those in the repository's main folder. Null when
/// none is left.
pub fn programPath(arena: std.mem.Allocator, io: std.Io, path_value: ?[]const u8, real_root: []const u8, git_dir: []const u8) error{ OutOfMemory, Canceled }!?[]const u8 {
    var main: ?[]const u8 = null;
    if (!paths.below(git_dir, real_root)) {
        // The safety check made sure that it is `worktrees/<name>` in the common folder.
        const common = std.fs.path.dirnamePosix(std.fs.path.dirnamePosix(git_dir) orelse return null) orelse return null;
        main = if (std.mem.eql(u8, std.fs.path.basename(common), ".git")) std.fs.path.dirnamePosix(common) else common;
    }
    return paths.programPath(arena, io, path_value, real_root, if (main) |m| &.{m} else &.{});
}

test "M3b R30: only the user's own git variables stay" {
```

In `src/shared/paths.zig`, replace:

```zig
fn below(path: []const u8, folder: []const u8) bool {
```

with (the doc comment above it stays as it is):

```zig
pub fn below(path: []const u8, folder: []const u8) bool {
```

In `src/tools/shell_tool.zig`, delete this block (from the doc comment to the array's closing `};`, and the blank line after it):

```zig
/// The user's own settings count, so those are set here that would make git start a program that
/// the project has: its own one by a relative name, or one that the settings of a submodule name.
const git_settings = [_][2][]const u8{
    .{ "diff.autoRefreshIndex", "false" },
    .{ "core.fsmonitor", "false" },
    .{ "core.hooksPath", "/dev/null" },
    // These run git in a submodule, also in one that only a commit names.
    .{ "diff.submodule", "short" },
    .{ "status.submoduleSummary", "false" },
    // These start the programs for signatures, which nothing that runs unasked needs.
    .{ "log.showSignature", "false" },
    .{ "format.pretty", "medium" },
    // So does `branch.sort`, and a setting cannot clear that.
    .{ "gpg.program", "/dev/null" },
    .{ "gpg.openpgp.program", "/dev/null" },
    .{ "gpg.x509.program", "/dev/null" },
    .{ "gpg.ssh.program", "/dev/null" },
};

```

Then replace:

```zig
fn gitEnv(ctx: *Context, git_dir: []const u8) !std.process.Environ.Map {
    var m = try ctx.env.clone(ctx.gpa);
    errdefer m.deinit();
    // They choose other repositories, objects, settings, programs and files to write to. Only what
    // stands for the user's own settings files stays.
    for (ctx.env.keys()) |k| {
        if (!std.mem.startsWith(u8, k, "GIT_")) continue;
        const own = for ([_][]const u8{ "GIT_CONFIG_GLOBAL", "GIT_CONFIG_SYSTEM", "GIT_CONFIG_NOSYSTEM", "GIT_CONFIG_COUNT", "GIT_ATTR_NOSYSTEM" }) |x| {
            if (std.mem.eql(u8, k, x)) break true;
        } else std.mem.startsWith(u8, k, "GIT_CONFIG_KEY_") or std.mem.startsWith(u8, k, "GIT_CONFIG_VALUE_");
        if (!own) _ = m.swapRemove(k);
    }
    try m.put("GIT_DIR", git_dir);
```

with:

```zig
fn gitEnv(ctx: *Context, git_dir: []const u8) !std.process.Environ.Map {
    var m = try shared.git_env.clean(ctx.gpa, ctx.env);
    errdefer m.deinit();
    try m.put("GIT_DIR", git_dir);
```

and replace:

```zig
    for (git_settings, n..) |s, i| {
        try m.put(try std.fmt.allocPrint(ctx.arena, "GIT_CONFIG_KEY_{d}", .{i}), s[0]);
        try m.put(try std.fmt.allocPrint(ctx.arena, "GIT_CONFIG_VALUE_{d}", .{i}), s[1]);
    }
    try m.put("GIT_CONFIG_COUNT", try std.fmt.allocPrint(ctx.arena, "{d}", .{n + git_settings.len}));
```

with:

```zig
    for (shared.git_env.settings, n..) |s, i| {
        try m.put(try std.fmt.allocPrint(ctx.arena, "GIT_CONFIG_KEY_{d}", .{i}), s[0]);
        try m.put(try std.fmt.allocPrint(ctx.arena, "GIT_CONFIG_VALUE_{d}", .{i}), s[1]);
    }
    try m.put("GIT_CONFIG_COUNT", try std.fmt.allocPrint(ctx.arena, "{d}", .{n + shared.git_env.settings.len}));
```

In `src/tools/git_files.zig`, replace everything from the line `/// The git folder of the project at \`real_root\` when \`git status\` and the like can start no` down to the end of `resolve` (the `}` before the line `// ---------------------------------------------------------------- tests`) with:

```zig
/// The git folder of the project at `real_root` when `git status` and the like can start no
/// program there; null when they can, or when that cannot be told.
pub fn check(ctx: *Context, real_root: []const u8) error{ OutOfMemory, Canceled }!?[]const u8 {
    return checkAt(ctx.arena, ctx.io, real_root);
}

/// `check` without a `Context` (M3b R30): `vcs` gets it as its `SafeCheck`. In `arena`.
pub fn checkAt(arena: std.mem.Allocator, io: std.Io, real_root: []const u8) error{ OutOfMemory, Canceled }!?[]const u8 {
    return find(arena, io, real_root) catch |e| switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.Canceled => error.Canceled,
        else => null,
    };
}

/// See `shared.git_env.programPath`.
pub fn programPath(ctx: *Context, real_root: []const u8, git_dir: []const u8) !?[]const u8 {
    return shared.git_env.programPath(ctx.arena, ctx.io, ctx.env.get("PATH"), real_root, git_dir);
}

fn find(a: std.mem.Allocator, io: std.Io, real_root: []const u8) !?[]const u8 {
    const dot_git = try std.fs.path.join(a, &.{ real_root, ".git" });
    const st = try std.Io.Dir.cwd().statFile(io, dot_git, .{ .follow_symlinks = false });
    const git_dir = switch (st.kind) {
        .directory => dot_git,
        .file => dir: {
            const text = try read(a, io, &.{dot_git}, 4096) orelse return null;
            if (!std.mem.startsWith(u8, text, "gitdir: ")) return null;
            break :dir try resolve(a, io, real_root, text["gitdir: ".len..]) orelse return null;
        },
        else => return null,
    };
    const common = if (try read(a, io, &.{ git_dir, "commondir" }, 4096)) |text| dir: {
        // Only as `git worktree add` makes it, and for this project.
        const c = try resolve(a, io, git_dir, text) orelse return null;
        if (!std.mem.eql(u8, std.fs.path.dirnamePosix(git_dir) orelse "", try std.fs.path.join(a, &.{ c, "worktrees" }))) return null;
        const back = try read(a, io, &.{ git_dir, "gitdir" }, 4096) orelse return null;
        const to = try resolve(a, io, git_dir, back) orelse return null;
        if (!std.mem.eql(u8, to, dot_git)) return null;
        break :dir c;
    } else dir: {
        // Not any folder that a `.git` file names.
        if (permissions.patterns.below(git_dir, real_root) == null) return null;
        break :dir git_dir;
    };

    const me = if (builtin.os.tag == .linux) std.os.linux.geteuid() else std.c.geteuid();
    for ([_][]const u8{ git_dir, common }) |d| if (try state_guard.ownerOf(d) != me) return null;
    // The folder of a linked worktree is in there, too.
    if (!try ownFiles(a, io, common)) return null;
    // Objects of other repositories.
    for ([_][]const u8{ "alternates", "http-alternates" }) |name| {
        const text = try read(a, io, &.{ common, "objects/info", name }, 4096) orelse continue;
        if (text.len > 4096) return null;
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |l| if (l.len > 0 and l[0] != '#') return null;
    }

    // Without these it is no repository for git, and `git diff` compares any two files.
    if (!git_repo.head(try read(a, io, &.{ git_dir, "HEAD" }, 4096) orelse return null)) return null;
    for ([_][]const u8{ "objects", "refs" }) |name| {
        const d = try std.Io.Dir.cwd().statFile(io, try std.fs.path.join(a, &.{ common, name }), .{ .follow_symlinks = false });
        if (d.kind != .directory) return null;
    }

    const format = git_repo.config(try read(a, io, &.{ common, "config" }, git_repo.max_config_bytes) orelse return null) orelse return null;
    if (try read(a, io, &.{ git_dir, "config.worktree" }, git_repo.max_config_bytes)) |text| if (git_repo.config(text) == null) return null;
    const hook = try std.fs.path.join(a, &.{ common, "hooks/post-index-change" });
    if (std.Io.Dir.cwd().statFile(io, hook, .{})) |h| {
        if (h.permissions.toMode() & 0o111 != 0) return null;
    } else |e| switch (e) {
        error.FileNotFound, error.NotDir => {},
        else => return e,
    }
    // None yet in a new repository.
    if (try read(a, io, &.{ git_dir, "index" }, git_repo.max_index_bytes)) |bytes| if (!git_repo.index(bytes, format)) return null;
    return git_dir;
}

/// Most names in a git folder that are looked at.
const max_names = 20_000;

/// Whether all that git reads in the folder `common` is in it: it follows links there, and shows
/// what is in many of those files. False when there are too many to tell.
fn ownFiles(a: std.mem.Allocator, io: std.Io, common: []const u8) !bool {
    var left: usize = max_names;
    var folders: std.ArrayList([]const u8) = .empty;
    try folders.append(a, "");
    while (folders.pop()) |folder| {
        const objects = std.mem.eql(u8, folder, "objects");
        var dir = try std.Io.Dir.cwd().openDir(io, if (folder.len == 0) common else try std.fs.path.join(a, &.{ common, folder }), .{ .iterate = true, .follow_symlinks = false });
        defer dir.close(io);
        var it = dir.iterate();
        while (try it.next(io)) |e| {
            if (left == 0) return false;
            left -= 1;
            // Not used by the commands that run unasked, and links in some projects.
            if (folder.len == 0 and permissions.command.isOneOf(&.{ "hooks", "modules", "annex" }, e.name)) continue;
            const kind = if (e.kind == .unknown) (try dir.statFile(io, e.name, .{ .follow_symlinks = false })).kind else e.kind;
            switch (kind) {
                // A socket is that of git's own file watcher.
                .file, .unix_domain_socket => {},
                // git shows nothing of an object that does not have the content that its name says.
                // The user's filter for LFS writes to `lfs/tmp` and `lfs/objects/ab/cd`.
                .directory => if (if (permissions.patterns.below(folder, "lfs")) |in|
                    (in.len == 0 and std.mem.eql(u8, e.name, "objects")) or std.mem.eql(u8, in, "/objects")
                else
                    !(objects and e.name.len == 2)) try folders.append(a, try std.fs.path.join(a, &.{ folder, e.name })),
                else => return false,
            }
        }
    }
    return true;
}

/// Null when the file does not exist. `max`: the most bytes it may have.
fn read(a: std.mem.Allocator, io: std.Io, parts: []const []const u8, max: usize) !?[]const u8 {
    const path = try std.fs.path.join(a, parts);
    var file = shared.regular_file.open(io, path, .{ .follow_symlinks = false }) catch |e| return if (e == error.FileNotFound) null else e;
    defer file.close(io);
    return try shared.regular_file.readOpenAlloc(io, file, a, max + 1);
}

/// The path that a file of git names, which is all that is in it.
fn resolve(a: std.mem.Allocator, io: std.Io, dir: []const u8, text: []const u8) !?[]const u8 {
    const name = std.mem.trimEnd(u8, text, "\r\n");
    if (name.len == 0 or name.len > std.Io.Dir.max_path_bytes or std.mem.indexOfAny(u8, name, "\x00\n") != null) return null;
    // Not cleaned by its text: git follows a link before a `..` after it.
    return state_guard.realPath(a, io, if (name[0] == '/') name else try std.fs.path.join(a, &.{ dir, name }));
}
```

In `src/tools/tools.zig`, replace:

```zig
pub const targets = @import("targets.zig");
```

with:

```zig
pub const targets = @import("targets.zig");
/// M3b R30: `checkAt` is `vcs`'s safety check.
pub const git_files = @import("git_files.zig");
```

- [ ] **Step 4: Run the tests**

Run: `zig build test -Dtest-filter="M3b R30" --summary all && zig build test -Dtest-filter="R13" --summary all && zig build test -Dtest-filter="shell" --summary all`
Expected: PASS. The `R13` tests are `git_files`'s and `gate`'s, and the `shell` tests are `shell_tool`'s, all unchanged.

Run: `wc -l src/shared/git_env.zig src/tools/git_files.zig src/tools/shell_tool.zig src/shared/paths.zig`
Expected: each under 1,450 (about 110, 550, 225 and 311).

- [ ] **Step 5: Run the whole check**

Run: `task fmt && task ci`
Expected: exit 0.

- [ ] **Step 6: Commit**

```bash
git add src/shared/git_env.zig src/shared/shared.zig src/shared/paths.zig src/tools/shell_tool.zig src/tools/git_files.zig src/tools/tools.zig
git commit -m "refactor(shared,tools): git settings, the GIT_* filter and the PATH rule move to shared/git_env.zig; git_files.checkAt without a Context

Claude-Session: https://claude.ai/code/session_013kg9L3isTJdk8x68gw6yuv"
```

---

### Task 2: The `vcs` module and its names

**Implements:** R28 (names, the suffix series), R35 (40 characters, 50 tries)

**Files:**
- Create: `src/vcs/vcs.zig` (front door)
- Create: `src/vcs/names.zig`
- Modify: `src/all_tests.zig`: import `vcs/vcs.zig`
- Test: `src/vcs/names.zig`

**Interfaces:**
- Consumes: `std.ascii.isAlphanumeric`, `std.ascii.toLower`; `@import("fuzz_seed").repeat` (tests).
- Produces:
  - `vcs.names.max_len = 40`, `vcs.names.max_tries = 50`, `vcs.names.fallback = "task"`;
  - `vcs.names.sanitize(buf: *[max_len]u8, requested: []const u8) []const u8` (in `buf`, or `fallback`);
  - `vcs.names.candidate(buf: *[max_len]u8, base: []const u8, i: u32) []const u8` (`base` for `i <= 1`, else `<base cut>-<i>`, within 40);
  - `vcs.names.valid(name: []const u8) bool`.

**Know this first:**
- `sanitize` never writes a dash that no character follows, so "cut to 40, then trimmed again" holds without a second pass. When a dash and the next character no longer both fit, the name ends before the dash.
- A byte of a UTF-8 sequence is not ASCII-alphanumeric, so it becomes `-` like any other character.

- [ ] **Step 1: Write the failing test**

Create `src/vcs/names.zig`:

```zig
//! M3b R28: worktree names, made from text that a user or a model gave. Only `a-z`, `0-9` and
//! `-`, at most 40 characters, never starting or ending with `-`.
const std = @import("std");

const repeat = @import("fuzz_seed").repeat;

test "M3b R28: names" {
    var buf: [max_len]u8 = undefined;
    for ([_][2][]const u8{
        .{ "Fix Auth!!", "fix-auth" },
        .{ "  --Hello__World--  ", "hello-world" },
        .{ "", "task" },
        .{ "!!!", "task" },
        .{ "Ünïcode", "n-code" },
        .{ "a/../b", "a-b" },
        .{ repeat("a", 41), repeat("a", 40) },
        .{ repeat("a", 39) ++ " b", repeat("a", 39) },
        .{ repeat("a", 38) ++ " b", repeat("a", 38) ++ "-b" },
    }) |c| try std.testing.expectEqualStrings(c[1], sanitize(&buf, c[0]));
}

test "M3b R28, R35: the suffix series stays within 40 characters" {
    var buf: [max_len]u8 = undefined;
    try std.testing.expectEqualStrings("fix-auth", candidate(&buf, "fix-auth", 1));
    try std.testing.expectEqualStrings("fix-auth-2", candidate(&buf, "fix-auth", 2));
    try std.testing.expectEqualStrings("fix-auth-50", candidate(&buf, "fix-auth", max_tries));
    try std.testing.expectEqualStrings(repeat("a", 37) ++ "-50", candidate(&buf, repeat("a", 40), 50));
    // A cut that ends in `-` drops it.
    try std.testing.expectEqualStrings(repeat("a", 36) ++ "-12", candidate(&buf, repeat("a", 36) ++ "-bcd", 12));
    try std.testing.expectEqual(@as(u32, 50), max_tries);
}

test "M3b R28: valid names" {
    for ([_][]const u8{ "x", "fix-auth", "x-50", repeat("a", 40) }) |n| try std.testing.expect(valid(n));
    for ([_][]const u8{ "", "-x", "x-", "X", "a b", "a/b", "..", repeat("a", 41) }) |n| try std.testing.expect(!valid(n));
}
```

Create `src/vcs/vcs.zig`:

```zig
//! M3b R28–R31: git worktrees for cx: names, the git runner, `git worktree list` and the
//! worktrees in `<main>/.worktrees`. Depends on `shared` only: the caller gives the safety check
//! (`tools.git_files.checkAt`).
const std = @import("std");
pub const names = @import("names.zig");

test {
    std.testing.refAllDecls(@This());
    _ = @import("names.zig");
}
```

In `src/all_tests.zig`, replace:

```zig
    _ = @import("ui/ui.zig");
```

with:

```zig
    _ = @import("ui/ui.zig");
    _ = @import("vcs/vcs.zig");
```

- [ ] **Step 2: Run the tests to see them fail**

Run: `zig build test -Dtest-filter="M3b R28" --summary all`
Expected: FAIL to compile: `use of undeclared identifier 'max_len'`.

- [ ] **Step 3: Write the code**

In `src/vcs/names.zig`, replace:

```zig
const std = @import("std");

const repeat = @import("fuzz_seed").repeat;
```

with:

```zig
const std = @import("std");

/// R35: the longest name.
pub const max_len = 40;
/// R35: `<n>`, then `<n>-2` to `<n>-50`.
pub const max_tries = 50;
/// The name of an empty request.
pub const fallback = "task";

/// R28: ASCII letters lowercased, every other character outside `a-z0-9-` turned into `-`, runs
/// of `-` joined, `-` trimmed at both ends, cut to 40 characters and trimmed again; `task` when
/// nothing is left. In `buf`, or static.
pub fn sanitize(buf: *[max_len]u8, requested: []const u8) []const u8 {
    var n: usize = 0;
    var dash = false;
    for (requested) |c| {
        const m: u8 = if (std.ascii.isAlphanumeric(c)) std.ascii.toLower(c) else '-';
        if (m == '-') {
            // Only between two characters: never at the start, and at the end only if one follows.
            dash = n > 0;
            continue;
        }
        if (dash) {
            if (n + 1 >= max_len) break;
            buf[n] = '-';
            n += 1;
            dash = false;
        }
        if (n == max_len) break;
        buf[n] = m;
        n += 1;
    }
    return if (n == 0) fallback else buf[0..n];
}

/// R28: the `i`th name to try for `base` (a `sanitize` result): `base` itself for 1, else
/// `base` cut so that `-<i>` fits within 40 characters, without a `-` before the suffix's.
pub fn candidate(buf: *[max_len]u8, base: []const u8, i: u32) []const u8 {
    if (i <= 1) {
        @memcpy(buf[0..base.len], base);
        return buf[0..base.len];
    }
    var suffix_buf: [12]u8 = undefined;
    const suffix = std.fmt.bufPrint(&suffix_buf, "-{d}", .{i}) catch unreachable;
    const keep = std.mem.trimEnd(u8, base[0..@min(base.len, max_len - suffix.len)], "-");
    @memcpy(buf[0..keep.len], keep);
    @memcpy(buf[keep.len..][0..suffix.len], suffix);
    return buf[0 .. keep.len + suffix.len];
}

/// Whether `name` could be one of R28's: 1 to 40 of `a-z0-9-`, without `-` at either end.
pub fn valid(name: []const u8) bool {
    if (name.len == 0 or name.len > max_len or name[0] == '-' or name[name.len - 1] == '-') return false;
    for (name) |c| switch (c) {
        'a'...'z', '0'...'9', '-' => {},
        else => return false,
    };
    return true;
}

const repeat = @import("fuzz_seed").repeat;
```

- [ ] **Step 4: Run the tests**

Run: `zig build test -Dtest-filter="M3b R28" --summary all`
Expected: PASS.

Run: `bash scripts/check-boundaries.sh && wc -l src/vcs/names.zig`
Expected: no output from the script, exit 0; about 110 lines.

- [ ] **Step 5: Run the whole check**

Run: `task fmt && task ci`
Expected: exit 0.

- [ ] **Step 6: Commit**

```bash
git add src/vcs/vcs.zig src/vcs/names.zig src/all_tests.zig
git commit -m "feat(vcs): the vcs module and R28's worktree names

Claude-Session: https://claude.ai/code/session_013kg9L3isTJdk8x68gw6yuv"
```

---

### Task 3: The git runner

**Implements:** R30 (the safety check first; the settings on the command line; the environment; the clean `PATH`; 30 s; 1 MiB; the cancel flag; the failure text), R35 (git output 1 MiB and 30 s per command)

**Files:**
- Create: `src/vcs/git.zig`
- Create: `src/vcs/testing.zig`: `TestRepo`, `trusting`, `refusing`
- Modify: `src/vcs/vcs.zig`: export `git`, `testing` and the names below
- Test: `src/vcs/git.zig`

**Interfaces:**
- Consumes:
  - `shared.git_env.clean`, `.settings`, `.programPath` (Task 1);
  - `shared.process.runSplit(gpa, io, opts: RunOptions, caps: SplitCaps) !SplitResult`, with `RunOptions{ argv, cwd: ?[]const u8, env: *const Environ.Map, timeout_ms: u64, cancel: ?*const std.atomic.Value(bool), … }`, `SplitCaps{ stdout_bytes, stderr_bytes }` and `SplitResult{ exit_code: ?u8, signaled, timed_out, cancelled, stdout, stderr, stdout_cut, stderr_cut, deinit(gpa) }`;
  - `shared.process.run(gpa, io, opts) !RunResult{ exit_code, output, … }` (tests);
  - `shared.secret.redact(gpa, text, secrets) ![]u8`;
  - `shared.sanitize.visible(gpa, bytes) ![]u8`, `shared.sanitize.line(gpa, bytes) ![]u8`;
  - `std.Io.Dir.realPathFileAbsoluteAlloc(io, path, gpa)`.
- Produces:
  - `vcs.SafeCheck = *const fn (arena: std.mem.Allocator, io: std.Io, real_root: []const u8) error{ OutOfMemory, Canceled }!?[]const u8`;
  - `vcs.Error = error{ OutOfMemory, Canceled, Failed, NotARepository }`;
  - `vcs.unsafe_text`, `vcs.not_a_repository_text`, `vcs.git.default_timeout_ms = 30_000`, `vcs.git.max_output_bytes = 1 << 20`, `vcs.git.max_reason_bytes = 200`;
  - `vcs.git.Kind = enum { read, write }` and `vcs.git.Out = struct { code: u8, stdout: []const u8 }`;
  - `vcs.Git{ gpa, io, env, safe, cancel: ?*const std.atomic.Value(bool) = null, secrets: []const []const u8 = &.{}, timeout_ms: u64 = 30_000, why: []const u8 = "" }`, with:
    - `fail(text) error{Failed}`;
    - `run(arena, dir, args, kind) Error![]const u8`;
    - `exec(arena, dir, args, kind, ok: []const u8) Error!Out`;
  - `vcs.testing.TestRepo`:
    - `init(with_commit: bool) !*TestRepo` and `deinit()`;
    - `sh(dir, line) !void` and `shOut(dir, line) ![]const u8`;
    - `git() Git`;
    - `path(rel) ![]const u8`, `read(rel) ![]const u8` and `exists(rel) bool`;
    - fields `tmp`, `arena`, `base`, `root`, `env`;
  - `vcs.testing.commit` (the commit command with the test identity), `vcs.testing.trusting`, `vcs.testing.refusing`.

**Know this first:**
- `std.process.spawn` resolves `argv[0]` through cx's own `PATH`. That is why `exec` finds `git` in the clean `PATH` and runs it by its absolute path.
- `process.runSplit` adds `AI_AGENT=cx` to the environment it is given (`childEnv`).
- The fake `git` scripts in the tests run with `PATH` set to their own folder only, so they call other programs by absolute path: `/usr/bin/env`, `/usr/bin/touch`, `/usr/bin/head`, `/usr/bin/tr` and `/bin/sleep`. These exist on macOS and on Linux.
- A fake `git` sees cx's settings first: `-c key=value` pairs, then the subcommand. The scripts find the subcommand as their last argument.

- [ ] **Step 1: Write the failing tests**

Create `src/vcs/testing.zig`:

```zig
//! Temp git repositories for tests (M3b Global Constraints): `GIT_CONFIG_GLOBAL=/dev/null`,
//! `GIT_CONFIG_NOSYSTEM=1`, `HOME` in the temp folder, and commits with
//! `-c user.name=… -c user.email=…`. The temp folder is inside this checkout; `repo` has a `.git`
//! of its own, so git never goes up to the checkout's.
const std = @import("std");
const shared = @import("../shared/shared.zig");
const git_mod = @import("git.zig");

/// `git commit -q` as `a <a@example.invalid>`.
pub const commit = "git -c user.name=a -c user.email=a@example.invalid commit -q";

pub const TestRepo = struct {
    gpa: std.mem.Allocator,
    tmp: std.testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    /// The temp folder, by its real path.
    base: []const u8,
    /// `<base>/repo`: a repository on `main`, with one commit (`a`) unless made without.
    root: []const u8,
    env: std.process.Environ.Map,

    pub fn init(with_commit: bool) !*TestRepo {
        const gpa = std.testing.allocator;
        const io = std.testing.io;
        const t = try gpa.create(TestRepo);
        errdefer gpa.destroy(t);
        t.gpa = gpa;
        t.tmp = std.testing.tmpDir(.{});
        errdefer t.tmp.cleanup();
        t.arena = .init(gpa);
        errdefer t.arena.deinit();
        const a = t.arena.allocator();
        try t.tmp.dir.createDirPath(io, "repo");
        t.base = try t.tmp.dir.realPathFileAlloc(io, ".", a);
        t.root = try std.fs.path.join(a, &.{ t.base, "repo" });
        t.env = .init(gpa);
        errdefer t.env.deinit();
        for ([_][2][]const u8{ .{ "PATH", "/usr/bin:/bin:/opt/homebrew/bin:/usr/local/bin" }, .{ "HOME", t.base }, .{ "GIT_CONFIG_GLOBAL", "/dev/null" }, .{ "GIT_CONFIG_NOSYSTEM", "1" } }) |v| try t.env.put(v[0], v[1]);
        try t.sh(t.root, "git -c init.defaultBranch=main init -q");
        if (with_commit) try t.sh(t.root, "echo one > a && git add a && " ++ commit ++ " -m one");
        return t;
    }

    pub fn deinit(t: *TestRepo) void {
        t.env.deinit();
        t.arena.deinit();
        t.tmp.cleanup();
        t.gpa.destroy(t);
    }

    /// `/bin/sh -c line` in `dir`; fails, after printing its output, on any exit but 0.
    pub fn sh(t: *TestRepo, dir: []const u8, line: []const u8) !void {
        _ = try t.shOut(dir, line);
    }

    /// `sh`, and its output (stdout, then stderr), in the arena.
    pub fn shOut(t: *TestRepo, dir: []const u8, line: []const u8) ![]const u8 {
        const out = try shared.process.run(t.gpa, std.testing.io, .{ .argv = &.{ "/bin/sh", "-c", line }, .cwd = dir, .env = &t.env, .timeout_ms = 60_000, .max_output_bytes = 1 << 16 });
        defer t.gpa.free(out.output);
        if (out.exit_code != 0) {
            std.debug.print("{s}\n{s}\n", .{ line, out.output });
            return error.CommandFailed;
        }
        return t.arena.allocator().dupe(u8, out.output);
    }

    /// A `Git` for this repository's environment that trusts every repository.
    pub fn git(t: *TestRepo) git_mod.Git {
        return .{ .gpa = t.gpa, .io = std.testing.io, .env = &t.env, .safe = trusting };
    }

    /// `<base>/<rel>`.
    pub fn path(t: *TestRepo, rel: []const u8) ![]const u8 {
        return std.fs.path.join(t.arena.allocator(), &.{ t.base, rel });
    }

    /// The file `<base>/<rel>`, in the arena.
    pub fn read(t: *TestRepo, rel: []const u8) ![]const u8 {
        return t.tmp.dir.readFileAlloc(std.testing.io, rel, t.arena.allocator(), .limited(1 << 20));
    }

    /// Whether anything is at `<base>/<rel>`.
    pub fn exists(t: *TestRepo, rel: []const u8) bool {
        _ = t.tmp.dir.statFile(std.testing.io, rel, .{ .follow_symlinks = false }) catch return false;
        return true;
    }
};

/// A `SafeCheck` that trusts the repository: the git folder that `<real_root>/.git` is or names.
pub fn trusting(arena: std.mem.Allocator, io: std.Io, real_root: []const u8) error{ OutOfMemory, Canceled }!?[]const u8 {
    const dot_git = try std.fs.path.join(arena, &.{ real_root, ".git" });
    const text = std.Io.Dir.cwd().readFileAlloc(io, dot_git, arena, .limited(4096)) catch |e| switch (e) {
        error.OutOfMemory, error.Canceled => |x| return x,
        // A folder.
        else => return dot_git,
    };
    if (!std.mem.startsWith(u8, text, "gitdir: ")) return null;
    return std.mem.trimEnd(u8, text["gitdir: ".len..], "\r\n");
}

/// A `SafeCheck` that trusts nothing.
pub fn refusing(arena: std.mem.Allocator, io: std.Io, real_root: []const u8) error{ OutOfMemory, Canceled }!?[]const u8 {
    _ = arena;
    _ = io;
    _ = real_root;
    return null;
}
```

Create `src/vcs/git.zig`:

```zig
//! M3b R30: every git command that cx runs itself.
const std = @import("std");
const shared = @import("../shared/shared.zig");
const testing = @import("testing.zig");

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
    g.timeout_ms = default_timeout_ms;
    try std.testing.expectError(error.Failed, g.run(a, t.root, &.{"bad"}, .read));
    try std.testing.expectEqualStrings("git bad failed: fatal: \\x1b[31mno\\x1b[0m [REDACTED] here", g.why);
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
```

In `src/vcs/vcs.zig`, replace:

```zig
pub const names = @import("names.zig");

test {
    std.testing.refAllDecls(@This());
    _ = @import("names.zig");
}
```

with:

```zig
pub const names = @import("names.zig");
pub const git = @import("git.zig");
/// Temp repositories, for tests here and in `cli` and `subagent`.
pub const testing = @import("testing.zig");
pub const Git = git.Git;
pub const SafeCheck = git.SafeCheck;
pub const Error = git.Error;
pub const unsafe_text = git.unsafe_text;
pub const not_a_repository_text = git.not_a_repository_text;

test {
    std.testing.refAllDecls(@This());
    _ = @import("names.zig");
    _ = @import("git.zig");
    _ = @import("testing.zig");
}
```

- [ ] **Step 2: Run the tests to see them fail**

Run: `zig build test -Dtest-filter="M3b R30" --summary all`
Expected: FAIL to compile: `'Git' is not marked 'pub'` or `use of undeclared identifier 'unsafe_text'`.

- [ ] **Step 3: Write the code**

In `src/vcs/git.zig`, replace:

```zig
//! M3b R30: every git command that cx runs itself.
const std = @import("std");
const shared = @import("../shared/shared.zig");
const testing = @import("testing.zig");
```

with:

```zig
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
        const sub = args[0];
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
        if (res.timed_out) return g.fail(try std.fmt.allocPrint(arena, "git {s} took longer than {d} s", .{ sub, g.timeout_ms / 1000 }));
        if (res.stdout_cut) return g.fail(try std.fmt.allocPrint(arena, "git {s} wrote more than 1 MiB", .{sub}));
        const code = res.exit_code orelse return g.fail(try std.fmt.allocPrint(arena, "git {s} failed: it was stopped by a signal", .{sub}));
        if (std.mem.indexOfScalar(u8, ok, code) == null) return g.fail(try g.reason(arena, sub, res.stderr, code));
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

/// At most `max` bytes of `text`, not ending inside a UTF-8 sequence.
fn cut(text: []const u8, max: usize) []const u8 {
    if (text.len <= max) return text;
    var n = max;
    while (n > 0 and (text[n] & 0xc0) == 0x80) n -= 1;
    return text[0..n];
}
```

- [ ] **Step 4: Run the tests**

Run: `zig build test -Dtest-filter="M3b R30" --summary all`
Expected: PASS. The timeout test takes about 1 s.

Run: `bash scripts/check-boundaries.sh && wc -l src/vcs/git.zig src/vcs/testing.zig`
Expected: exit 0; about 230 and 110 lines.

- [ ] **Step 5: Run the whole check**

Run: `task fmt && task ci`
Expected: exit 0.

- [ ] **Step 6: Commit**

```bash
git add src/vcs/git.zig src/vcs/testing.zig src/vcs/vcs.zig
git commit -m "feat(vcs): the git runner: safety check first, settings on the command line, clean environment and PATH, 30 s and 1 MiB caps

Claude-Session: https://claude.ai/code/session_013kg9L3isTJdk8x68gw6yuv"
```

---

### Task 4: The porcelain parser and its fuzz target

**Implements:** R31 (`git worktree list --porcelain`), R36 (`git_worktree_list`)

**Files:**
- Create: `src/vcs/porcelain.zig`
- Create: `tests/fuzz/corpus/git_worktree_list/seed-1.bin`
- Modify: `src/vcs/vcs.zig`: export `porcelain`
- Modify: `src/fuzz_targets.zig`: import `vcs/porcelain.zig`
- Modify: `tests/fuzz/targets.json`: the entry `git_worktree_list`
- Test: `src/vcs/porcelain.zig`

**Interfaces:**
- Consumes: `@import("fuzz_seed").slice`, `.repeat` (tests).
- Produces:
  - `vcs.porcelain.max_bytes = 1 << 20` and `vcs.porcelain.max_entries = 10_000`;
  - `vcs.porcelain.Entry{ path, head = "", branch = "", bare = false, detached = false, locked = false, prunable = false }`;
  - `vcs.porcelain.ParseError = error{ OutOfMemory, TooLarge }`;
  - `vcs.porcelain.parse(arena, bytes) ParseError![]Entry`. The strings in the entries are slices of `bytes`.

**Know this first:**
- The format is one block per worktree, separated by blank lines: `worktree <path>`, then `HEAD <hash>`, then `branch refs/heads/<name>` or `detached`, or `bare` alone. `locked [<reason>]` and `prunable [<reason>]` may follow.
- Lines before the first `worktree` line and unknown keys are skipped. A key after a blank line, before the next `worktree` line, belongs to no entry.
- `scripts/check-fuzz-registry.py` checks three things: the target's test name is in a file that `src/fuzz_targets.zig` imports, `tests/fuzz/corpus/<name>/` has a seed, and every corpus folder has an entry.

- [ ] **Step 1: Write the failing test**

Create `src/vcs/porcelain.zig`:

```zig
//! M3b R31, R36: `git worktree list --porcelain`, parsed. Git prints it for a repository that a
//! project may have prepared, so nothing in it is trusted: `Worktrees` keeps only the entries of
//! its own names.
const std = @import("std");

const seed = @import("fuzz_seed");

const sample =
    \\worktree /r/main
    \\HEAD acd8f94f2af23f42caa7de94502f1f6de1e92639
    \\branch refs/heads/main
    \\
    \\worktree /r/main/.worktrees/x
    \\HEAD 11371e70b5d88e25723f59e4c57cba64514dd739
    \\branch refs/heads/cx/x
    \\locked on a stick
    \\
    \\worktree /r/main/.worktrees/y
    \\HEAD acd8f94f2af23f42caa7de94502f1f6de1e92639
    \\detached
    \\prunable gitdir file points to non-existent location
    \\
;

test "M3b R31: worktree list --porcelain" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const got = try parse(a, sample);
    try std.testing.expectEqual(@as(usize, 3), got.len);
    try std.testing.expectEqualStrings("/r/main", got[0].path);
    try std.testing.expectEqualStrings("refs/heads/main", got[0].branch);
    try std.testing.expectEqualStrings("acd8f94f2af23f42caa7de94502f1f6de1e92639", got[0].head);
    try std.testing.expect(!got[0].locked and !got[0].prunable and !got[0].detached);
    try std.testing.expectEqualStrings("refs/heads/cx/x", got[1].branch);
    try std.testing.expect(got[1].locked);
    try std.testing.expect(got[2].detached and got[2].prunable);
    try std.testing.expectEqualStrings("", got[2].branch);
    // A bare repository, keys before any entry and after a blank line, an unknown key.
    const odd = try parse(a, "branch refs/heads/cx/stray\n\nworktree /b\nbare\nfuture x\n\nbranch refs/heads/cx/after\n");
    try std.testing.expectEqual(@as(usize, 1), odd.len);
    try std.testing.expect(odd[0].bare);
    try std.testing.expectEqualStrings("", odd[0].branch);
    try std.testing.expectEqual(@as(usize, 0), (try parse(a, "")).len);
}

test "M3b R35: more than 1 MiB is refused" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const big = try arena.allocator().alloc(u8, max_bytes + 1);
    @memset(big, '\n');
    try std.testing.expectError(error.TooLarge, parse(arena.allocator(), big));
}

test "fuzz: git_worktree_list" {
    try std.testing.fuzz({}, struct {
        fn one(_: void, smith: *std.testing.Smith) !void {
            var buf: [4096]u8 = undefined;
            const bytes = buf[0..smith.slice(&buf)];
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            const entries = try parse(arena.allocator(), bytes);
            try std.testing.expect(entries.len <= max_entries);
            const lo = @intFromPtr(bytes.ptr);
            for (entries) |e| for ([_][]const u8{ e.path, e.head, e.branch }) |s| {
                // Each a piece of one line of the input.
                try std.testing.expect(std.mem.indexOfScalar(u8, s, '\n') == null);
                if (s.len > 0) try std.testing.expect(@intFromPtr(s.ptr) >= lo and @intFromPtr(s.ptr) + s.len <= lo + bytes.len);
            };
        }
    }.one, .{ .corpus = &.{seed.slice(sample)} });
}
```

In `src/vcs/vcs.zig`, replace:

```zig
pub const git = @import("git.zig");
```

with:

```zig
pub const git = @import("git.zig");
pub const porcelain = @import("porcelain.zig");
```

and replace:

```zig
    _ = @import("git.zig");
```

with:

```zig
    _ = @import("git.zig");
    _ = @import("porcelain.zig");
```

In `src/fuzz_targets.zig`, replace:

```zig
    _ = @import("subagent/task_tool.zig");
```

with:

```zig
    _ = @import("subagent/task_tool.zig");
    _ = @import("vcs/porcelain.zig");
```

In `tests/fuzz/targets.json`, replace:

```json
  {"name": "task_args", "module": "cx", "test": "fuzz: task_args", "iterations": 200000}
```

with:

```json
  {"name": "task_args", "module": "cx", "test": "fuzz: task_args", "iterations": 200000},
  {"name": "git_worktree_list", "module": "cx", "test": "fuzz: git_worktree_list", "iterations": 200000}
```

Write the seed:

```bash
mkdir -p tests/fuzz/corpus/git_worktree_list
python3 -c 'import struct,sys; d=sys.argv[1].encode(); sys.stdout.buffer.write(struct.pack("<I",len(d))+d)' "$(printf 'worktree /r/main\nHEAD acd8f94f2af23f42caa7de94502f1f6de1e92639\nbranch refs/heads/main\n\nworktree /r/main/.worktrees/x\nHEAD 11371e70b5d88e25723f59e4c57cba64514dd739\nbranch refs/heads/cx/x\nlocked\n\nworktree /r/main/.worktrees/y\ndetached\nprunable gone\n')" > tests/fuzz/corpus/git_worktree_list/seed-1.bin
```

- [ ] **Step 2: Run the tests to see them fail**

Run: `zig build test -Dtest-filter="porcelain" --summary all; zig build test -Dtest-filter="M3b R31" --summary all`
Expected: FAIL to compile: `use of undeclared identifier 'parse'`.

- [ ] **Step 3: Write the code**

In `src/vcs/porcelain.zig`, replace:

```zig
const std = @import("std");

const seed = @import("fuzz_seed");
```

with:

```zig
const std = @import("std");

/// R35: git's output is cut there already (`Git`); this holds for any caller.
pub const max_bytes = 1 << 20;
pub const max_entries = 10_000;

pub const Entry = struct {
    path: []const u8,
    head: []const u8 = "",
    /// `refs/heads/…`; empty when detached or bare.
    branch: []const u8 = "",
    bare: bool = false,
    detached: bool = false,
    locked: bool = false,
    /// Its folder is gone, git says.
    prunable: bool = false,
};

pub const ParseError = error{ OutOfMemory, TooLarge };

/// The worktrees in `bytes`, in their order. The strings are slices of `bytes`.
pub fn parse(arena: std.mem.Allocator, bytes: []const u8) ParseError![]Entry {
    if (bytes.len > max_bytes) return error.TooLarge;
    var out: std.ArrayList(Entry) = .empty;
    // Whether the lines go to the last entry: from its `worktree` line to a blank line.
    var open = false;
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) {
            open = false;
            continue;
        }
        const sp = std.mem.indexOfScalar(u8, line, ' ');
        const key = if (sp) |i| line[0..i] else line;
        const value = if (sp) |i| line[i + 1 ..] else "";
        if (std.mem.eql(u8, key, "worktree")) {
            if (out.items.len == max_entries) return error.TooLarge;
            try out.append(arena, .{ .path = value });
            open = true;
            continue;
        }
        if (!open) continue;
        const e = &out.items[out.items.len - 1];
        if (std.mem.eql(u8, key, "HEAD")) {
            e.head = value;
        } else if (std.mem.eql(u8, key, "branch")) {
            e.branch = value;
        } else if (std.mem.eql(u8, key, "bare")) {
            e.bare = true;
        } else if (std.mem.eql(u8, key, "detached")) {
            e.detached = true;
        } else if (std.mem.eql(u8, key, "locked")) {
            e.locked = true;
        } else if (std.mem.eql(u8, key, "prunable")) {
            e.prunable = true;
        }
    }
    return out.items;
}

const seed = @import("fuzz_seed");
```

- [ ] **Step 4: Run the tests**

Run: `zig build test -Dtest-filter="M3b R31: worktree list" --summary all && zig build test -Dtest-filter="M3b R35: more than 1 MiB" --summary all && python3 scripts/check-fuzz-registry.py`
Expected: PASS; the registry check exits 0.

Run: `zig build fuzz -Dfuzz-target=git_worktree_list --summary all`
Expected: PASS (the seed runs as a test).

Run: `wc -l src/vcs/porcelain.zig`
Expected: about 140.

- [ ] **Step 5: Run the whole check**

Run: `task fmt && task ci`
Expected: exit 0.

- [ ] **Step 6: Commit**

```bash
git add src/vcs/porcelain.zig src/vcs/vcs.zig src/fuzz_targets.zig tests/fuzz/targets.json tests/fuzz/corpus/git_worktree_list/seed-1.bin
git commit -m "feat(vcs): parse git worktree list --porcelain, with the fuzz target git_worktree_list

Claude-Session: https://claude.ai/code/session_013kg9L3isTJdk8x68gw6yuv"
```

---

### Task 5: `Worktrees`

**Implements:** R28 (taken names and the 51st), R29, R30 (hooks never run), R31, R35 (50 tries)

**Files:**
- Create: `src/vcs/worktrees.zig`
- Create: `src/vcs/worktrees_test.zig`
- Modify: `src/vcs/vcs.zig`: export `worktrees`, `Worktrees`, `Made`, `Listed`, `State`, `Changes`; import the test file
- Test: `src/vcs/worktrees_test.zig`

**Interfaces:**
- Consumes:
  - `vcs.Git.run`, `.exec`, `.fail`, `.why`, and `vcs.git.not_a_repository_text` (Task 3);
  - `vcs.names.sanitize`, `.candidate`, `.valid`, `.max_len`, `.max_tries` (Task 2);
  - `vcs.porcelain.parse` (Task 4);
  - `shared.regular_file.readAlloc(io, path, gpa, limit) ![]u8` (`error.StreamTooLong` at `limit` bytes or more) and `shared.sanitize.line`;
  - `vcs.testing.TestRepo` and `vcs.testing.commit` (tests).
- Produces:
  - `vcs.worktrees.folder = ".worktrees"`, `.exclude_line = "/.worktrees/"`, `.no_commit_text`, `.base_file = "cx-base"`;
  - `vcs.Made{ name, path, branch, dirty_source: bool }`;
  - `vcs.State = enum { changes, clean, missing }`;
  - `vcs.Listed{ name, branch, path, state: State }` (`branch` is `cx/<name>`);
  - `vcs.Changes{ files: []const []const u8, commits: u64 }` (`files` are `XY path` lines);
  - `vcs.Worktrees{ git: *Git, arena, here, main, common }`, with:
    - `open(arena, git: *Git, project_root) Error!Worktrees`;
    - `create(requested) Error!Made`;
    - `list() Error![]Listed`;
    - `find(name) Error!?Listed` (its state is `missing` or `clean`; changes are not looked at);
    - `changes(name) Error!Changes`;
    - `remove(name, force: bool) Error!void`;
    - `exclude() Error!void`.

**Know this first:**
- `git rev-parse --path-format=absolute --git-common-dir` prints the main folder's `.git` from the main folder and from any linked worktree (tried with git 2.54).
- In a repository without a commit, `git rev-parse --verify -q HEAD` exits 1 and prints nothing.
- `git check-ignore -q .worktrees/` exits 0 when the folder is ignored, also before it exists; 1 when it is not; 128 on an error.
- `git worktree add` makes `.worktrees/` when needed. It names the entry folder `<common>/worktrees/<id>` after the worktree's folder name, and writes `<path>/.git` into its `gitdir` file. `cx-base` goes in that entry folder.
- `git worktree list --porcelain` keeps listing an entry whose folder was deleted, marked `prunable`.
- `git init` writes a commented `info/exclude`, so the tests count the line, not the whole file.

- [ ] **Step 1: Write the failing tests**

Create `src/vcs/worktrees_test.zig`:

```zig
//! M3b R28–R31 against temp repositories (`vcs.testing`): create, list, changes and remove, from
//! the main folder and from inside a worktree.
const std = @import("std");
const git_mod = @import("git.zig");
const worktrees = @import("worktrees.zig");
const testing = @import("testing.zig");
const Worktrees = worktrees.Worktrees;
const TestRepo = testing.TestRepo;
const io = std.testing.io;

fn has(hay: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, hay, needle) != null;
}

test "M3b R28, R29: create makes cx/<name> in the main folder's .worktrees, records its base, and excludes the folder once" {
    const t = try TestRepo.init(true);
    defer t.deinit();
    var g = t.git();
    var w = try Worktrees.open(t.arena.allocator(), &g, t.root);
    try std.testing.expectEqualStrings(t.root, w.main);
    const made = try w.create("Fix Auth!!");
    try std.testing.expectEqualStrings("fix-auth", made.name);
    try std.testing.expectEqualStrings(try t.path("repo/.worktrees/fix-auth"), made.path);
    try std.testing.expectEqualStrings("cx/fix-auth", made.branch);
    try std.testing.expect(!made.dirty_source);
    try std.testing.expectEqualStrings("cx/fix-auth\n", try t.shOut(made.path, "git branch --show-current"));
    try std.testing.expectEqualStrings(try t.shOut(t.root, "git rev-parse HEAD"), try t.read("repo/.git/worktrees/fix-auth/cx-base"));
    // R31: clean right after create, by its base.
    const listed = try w.list();
    try std.testing.expectEqual(@as(usize, 1), listed.len);
    try std.testing.expectEqual(worktrees.State.clean, listed[0].state);
    try std.testing.expectEqualStrings("fix-auth-2", (try w.create("fix auth")).name);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, try t.read("repo/.git/info/exclude"), "/.worktrees/\n"));
    try std.testing.expect(!t.exists("repo/.gitignore"));
    // The main folder stays clean: `.worktrees` is excluded.
    try std.testing.expectEqualStrings("", try t.shOut(t.root, "git status --porcelain=v1"));
    // A folder with changes is told.
    try t.sh(t.root, "echo two > a");
    try std.testing.expect((try w.create("x")).dirty_source);
}

test "M3b R28, R35: a taken folder of any kind or a taken branch moves to the next name; the 51st fails" {
    const t = try TestRepo.init(true);
    defer t.deinit();
    try t.sh(t.root, "mkdir .worktrees && touch .worktrees/x && ln -s nowhere .worktrees/x-2 && for i in $(seq 3 25); do mkdir .worktrees/x-$i; done && for i in $(seq 26 50); do git branch cx/x-$i; done");
    var g = t.git();
    var w = try Worktrees.open(t.arena.allocator(), &g, t.root);
    try std.testing.expectError(error.Failed, w.create("x"));
    try std.testing.expectEqualStrings("no free worktree name: x and x-2 to x-50 are taken", g.why);
    try t.sh(t.root, "rmdir .worktrees/x-7");
    try std.testing.expectEqualStrings("x-7", (try w.create("X")).name);
    // None of what was there is listed: only the one cx made.
    const listed = try w.list();
    try std.testing.expectEqual(@as(usize, 1), listed.len);
    try std.testing.expectEqualStrings("x-7", listed[0].name);
}

test "M3b R31: only cx worktrees directly in .worktrees are listed or removed" {
    const t = try TestRepo.init(true);
    defer t.deinit();
    const a = t.arena.allocator();
    var g = t.git();
    var w = try Worktrees.open(a, &g, t.root);
    _ = try w.create("mine");
    try t.sh(t.root, "mkdir -p .worktrees/notes && git worktree add -q -b feature/x .worktrees/feat && git worktree add -q -b cx/out ../out && git worktree add -q -b cx/other .worktrees/renamed");
    const listed = try w.list();
    try std.testing.expectEqual(@as(usize, 1), listed.len);
    try std.testing.expectEqualStrings("mine", listed[0].name);
    try std.testing.expectEqualStrings("cx/mine", listed[0].branch);
    for ([_][]const u8{ "feat", "out", "renamed", "notes", "other" }) |n| {
        try std.testing.expectError(error.Failed, w.remove(n, true));
        try std.testing.expectEqualStrings(try std.fmt.allocPrint(a, "no cx worktree named {s}", .{n}), g.why);
    }
    for ([_][]const u8{ "repo/.worktrees/feat", "out", "repo/.worktrees/renamed", "repo/.worktrees/notes" }) |p| try std.testing.expect(t.exists(p));
}

test "M3b R31: changes counts files and new commits from the base; remove refuses them without --force" {
    const t = try TestRepo.init(true);
    defer t.deinit();
    var g = t.git();
    var w = try Worktrees.open(t.arena.allocator(), &g, t.root);
    const b = try w.create("b");
    try t.sh(b.path, "echo x > new.txt");
    var ch = try w.changes("b");
    try std.testing.expectEqual(@as(usize, 1), ch.files.len);
    try std.testing.expectEqualStrings("?? new.txt", ch.files[0]);
    try std.testing.expectEqual(@as(u64, 0), ch.commits);
    try std.testing.expectEqual(worktrees.State.changes, (try w.list())[0].state);
    try std.testing.expectError(error.Failed, w.remove("b", false));
    try std.testing.expectEqualStrings("worktree b has 1 changed files and 0 new commits; pass --force to remove it", g.why);
    // A new commit after create counts 1 from `cx-base`.
    try t.sh(b.path, "git add new.txt && " ++ testing.commit ++ " -m two");
    ch = try w.changes("b");
    try std.testing.expectEqual(@as(usize, 0), ch.files.len);
    try std.testing.expectEqual(@as(u64, 1), ch.commits);
    try std.testing.expectError(error.Failed, w.remove("b", false));
    try std.testing.expectEqualStrings("worktree b has 0 changed files and 1 new commits; pass --force to remove it", g.why);
    // Without a base: the commits that no other local branch has.
    try t.sh(t.root, "rm .git/worktrees/b/cx-base");
    try std.testing.expectEqual(@as(u64, 1), (try w.changes("b")).commits);
    try t.sh(t.root, "git branch keep cx/b");
    try std.testing.expectEqual(@as(u64, 0), (try w.changes("b")).commits);
    try t.sh(t.root, "git branch -D keep");
    try w.remove("b", true);
    try std.testing.expect(!t.exists("repo/.worktrees/b"));
    try std.testing.expectEqualStrings("", try t.shOut(t.root, "git branch --list cx/b"));
    // A clean one goes without --force.
    _ = try w.create("c");
    try w.remove("c", false);
    try std.testing.expectEqual(@as(usize, 0), (try w.list()).len);
    try std.testing.expectError(error.Failed, w.changes("c"));
    try std.testing.expectEqualStrings("no cx worktree named c", g.why);
}

test "M3b R31: removing a missing worktree deletes only its own entry" {
    const t = try TestRepo.init(true);
    defer t.deinit();
    var g = t.git();
    var w = try Worktrees.open(t.arena.allocator(), &g, t.root);
    _ = try w.create("m");
    try t.sh(t.root, "git worktree add -q -b other ../other && rm -rf .worktrees/m ../other");
    const listed = try w.list();
    try std.testing.expectEqual(@as(usize, 1), listed.len);
    try std.testing.expectEqual(worktrees.State.missing, listed[0].state);
    try w.remove("m", false);
    const left = try t.shOut(t.root, "git worktree list --porcelain");
    try std.testing.expect(has(left, "/other\n") and !has(left, "/.worktrees/m"));
    try std.testing.expect(!t.exists("repo/.git/worktrees/m"));
    try std.testing.expectEqualStrings("", try t.shOut(t.root, "git branch --list cx/m"));
}

test "M3b R29: from inside a worktree, create and list use the main folder's .worktrees" {
    const t = try TestRepo.init(true);
    defer t.deinit();
    var g = t.git();
    var w = try Worktrees.open(t.arena.allocator(), &g, t.root);
    const x = try w.create("x");
    var inside = try Worktrees.open(t.arena.allocator(), &g, x.path);
    try std.testing.expectEqualStrings(t.root, inside.main);
    try std.testing.expectEqualStrings(try t.path("repo/.worktrees/y"), (try inside.create("y")).path);
    const listed = try inside.list();
    try std.testing.expectEqual(@as(usize, 2), listed.len);
    try std.testing.expectEqualStrings("x", listed[0].name);
    try std.testing.expectEqualStrings("y", listed[1].name);
    try std.testing.expect(!t.exists("repo/.worktrees/x/.worktrees"));
}

test "M3b R29: no commit yet, and no repository" {
    const t = try TestRepo.init(false);
    defer t.deinit();
    var g = t.git();
    var w = try Worktrees.open(t.arena.allocator(), &g, t.root);
    try std.testing.expectError(error.Failed, w.create("x"));
    try std.testing.expectEqualStrings(worktrees.no_commit_text, g.why);
    try std.testing.expectError(error.NotARepository, Worktrees.open(t.arena.allocator(), &g, t.base));
    try std.testing.expectEqualStrings(git_mod.not_a_repository_text, g.why);
}

test "M3b R30: hooks never run" {
    const t = try TestRepo.init(true);
    defer t.deinit();
    const a = t.arena.allocator();
    try t.tmp.dir.createDirPath(io, "repo/.git/hooks");
    try t.tmp.dir.writeFile(io, .{ .sub_path = "repo/.git/hooks/post-checkout", .data = try std.fmt.allocPrint(a, "#!/bin/sh\n/usr/bin/touch '{s}'\n", .{try t.path("hook-ran")}) });
    try t.sh(t.root, "chmod +x .git/hooks/post-checkout");
    var g = t.git();
    var w = try Worktrees.open(a, &g, t.root);
    _ = try w.create("h");
    try std.testing.expect(!t.exists("hook-ran"));
    // The same hook runs for a git without cx's settings.
    try t.sh(t.root, "git worktree add -q -b plain ../plain");
    try std.testing.expect(t.exists("hook-ran"));
}
```

In `src/vcs/vcs.zig`, replace:

```zig
pub const porcelain = @import("porcelain.zig");
```

with:

```zig
pub const porcelain = @import("porcelain.zig");
pub const worktrees = @import("worktrees.zig");
pub const Worktrees = worktrees.Worktrees;
pub const Made = worktrees.Made;
pub const Listed = worktrees.Listed;
pub const State = worktrees.State;
pub const Changes = worktrees.Changes;
```

and replace:

```zig
    _ = @import("porcelain.zig");
```

with:

```zig
    _ = @import("porcelain.zig");
    _ = @import("worktrees.zig");
    _ = @import("worktrees_test.zig");
```

- [ ] **Step 2: Run the tests to see them fail**

Run: `zig build test -Dtest-filter="M3b R29" --summary all`
Expected: FAIL to compile: `unable to load 'src/vcs/worktrees.zig'` (file not found).

- [ ] **Step 3: Write the code**

Create `src/vcs/worktrees.zig`:

```zig
//! M3b R29, R31: cx's worktrees of a repository, `<main>/.worktrees/<name>` on `cx/<name>`.
//! Nothing else in `.worktrees`, and no other worktree or branch, is listed, changed or removed.
const std = @import("std");
const shared = @import("../shared/shared.zig");
const git_mod = @import("git.zig");
const names = @import("names.zig");
const porcelain = @import("porcelain.zig");
const Git = git_mod.Git;
const Error = git_mod.Error;

/// The folder in the main folder that holds cx's worktrees.
pub const folder = ".worktrees";
/// R29: the line in `<common>/info/exclude`.
pub const exclude_line = "/.worktrees/";
pub const no_commit_text = "the repository has no commit yet; a worktree needs one";
/// R29: in a worktree's entry folder `<common>/worktrees/<id>`, the commit it was made from.
pub const base_file = "cx-base";
const branch_prefix = "refs/heads/cx/";
const max_small_bytes = 4096;
const max_exclude_bytes = 1 << 20;
/// Most entry folders in `<common>/worktrees` looked at.
const max_entries = 10_000;

pub const Made = struct {
    name: []const u8,
    path: []const u8,
    /// `cx/<name>`.
    branch: []const u8,
    /// R32: the folder cx runs in had changes or untracked files.
    dirty_source: bool,
};

pub const State = enum { changes, clean, missing };

pub const Listed = struct {
    name: []const u8,
    /// `cx/<name>`.
    branch: []const u8,
    path: []const u8,
    state: State,
};

pub const Changes = struct {
    /// `git status --porcelain=v1` lines (`XY path`), untracked files one by one.
    files: []const []const u8,
    commits: u64,
};

pub const Worktrees = struct {
    git: *Git,
    /// Holds every result.
    arena: std.mem.Allocator,
    /// The folder cx runs in: its `HEAD` and changes are those of a new worktree's start.
    here: []const u8,
    /// R29: the repository's main folder.
    main: []const u8,
    /// The common git folder.
    common: []const u8,

    /// The worktrees of the repository of `project_root`. `NotARepository` when it has no `.git`.
    pub fn open(arena: std.mem.Allocator, git: *Git, project_root: []const u8) Error!Worktrees {
        const dot_git = try std.fs.path.join(arena, &.{ project_root, ".git" });
        if (std.Io.Dir.cwd().statFile(git.io, dot_git, .{ .follow_symlinks = false })) |_| {} else |e| switch (e) {
            error.Canceled => return error.Canceled,
            error.FileNotFound, error.NotDir => {
                git.why = git_mod.not_a_repository_text;
                return error.NotARepository;
            },
            // The safety check says what it is.
            else => {},
        }
        const out = try git.run(arena, project_root, &.{ "rev-parse", "--path-format=absolute", "--git-common-dir" }, .read);
        const common = std.mem.trimEnd(u8, out, "\r\n");
        if (common.len == 0 or common[0] != '/' or std.mem.indexOfScalar(u8, common, '\n') != null) return git.fail("git rev-parse gave no git folder");
        // Not `shared.paths.worktreeMain`, which gives null inside `<main>/.worktrees/<n>`.
        const main = if (std.mem.endsWith(u8, common, "/.git")) common[0 .. common.len - "/.git".len] else common;
        return .{ .git = git, .arena = arena, .here = project_root, .main = main, .common = common };
    }

    /// R28, R29: a new worktree for `requested` (any text), on a new branch from `HEAD` of the
    /// folder cx runs in.
    pub fn create(w: *Worktrees, requested: []const u8) Error!Made {
        const a = w.arena;
        const head = try w.git.exec(a, w.here, &.{ "rev-parse", "--verify", "-q", "HEAD" }, .read, &.{ 0, 1 });
        if (head.code != 0) return w.git.fail(no_commit_text);
        const base = std.mem.trimEnd(u8, head.stdout, "\r\n");
        try w.exclude();
        const dirty = (try w.git.run(a, w.here, &.{ "status", "--porcelain=v1" }, .read)).len > 0;
        const name = try w.freeName(requested);
        const path = try std.fs.path.join(a, &.{ w.main, folder, name });
        const branch = try std.fmt.allocPrint(a, "cx/{s}", .{name});
        _ = try w.git.run(a, w.here, &.{ "worktree", "add", "-q", "-b", branch, path, "HEAD" }, .write);
        // Without it, `changes` counts the commits that no other branch has.
        if (try w.entryOf(path)) |entry| {
            const file = try std.fs.path.join(a, &.{ entry, base_file });
            std.Io.Dir.cwd().writeFile(w.git.io, .{ .sub_path = file, .data = try std.mem.concat(a, u8, &.{ base, "\n" }) }) catch |e| switch (e) {
                error.Canceled => return error.Canceled,
                else => {},
            };
        }
        return .{ .name = name, .path = path, .branch = branch, .dirty_source = dirty };
    }

    /// R31: each cx worktree with its state.
    pub fn list(w: *Worktrees) Error![]Listed {
        const all = try w.entries();
        for (all) |*l| {
            if (l.state == .missing) continue;
            const ch = try w.changesOf(l.*);
            if (ch.files.len > 0 or ch.commits > 0) l.state = .changes;
        }
        return all;
    }

    /// The cx worktree `name`; its state is `missing` or `clean` (changes are not looked at).
    pub fn find(w: *Worktrees, name: []const u8) Error!?Listed {
        for (try w.entries()) |l| if (std.mem.eql(u8, l.name, name)) return l;
        return null;
    }

    /// R31: the changed files and new commits of `name`. A missing one's files count 0.
    pub fn changes(w: *Worktrees, name: []const u8) Error!Changes {
        const l = try w.find(name) orelse return w.git.fail(try w.noSuch(name));
        if (l.state == .missing) return .{ .files = &.{}, .commits = try w.commitsOf(l) };
        return w.changesOf(l);
    }

    /// R31: the worktree `name` and its branch. Without `force`, only when it has no changes.
    pub fn remove(w: *Worktrees, name: []const u8, force: bool) Error!void {
        const a = w.arena;
        const l = try w.find(name) orelse return w.git.fail(try w.noSuch(name));
        if (!force) {
            const ch: Changes = if (l.state == .missing) .{ .files = &.{}, .commits = try w.commitsOf(l) } else try w.changesOf(l);
            if (ch.files.len > 0 or ch.commits > 0)
                return w.git.fail(try std.fmt.allocPrint(a, "worktree {s} has {d} changed files and {d} new commits; pass --force to remove it", .{ l.name, ch.files.len, ch.commits }));
        }
        if (l.state == .missing) {
            // Only this entry: never a whole-repository `git worktree prune`.
            if (try w.entryOf(l.path)) |entry| std.Io.Dir.cwd().deleteTree(w.git.io, entry) catch |e| switch (e) {
                error.Canceled => return error.Canceled,
                else => return w.git.fail(try std.fmt.allocPrint(a, "{s} cannot be removed: {t}", .{ entry, e })),
            };
        } else if (force) {
            _ = try w.git.run(a, w.main, &.{ "worktree", "remove", "--force", l.path }, .write);
        } else {
            _ = try w.git.run(a, w.main, &.{ "worktree", "remove", l.path }, .write);
        }
        _ = try w.git.run(a, w.main, &.{ "branch", "-D", l.branch }, .write);
    }

    /// R29: `/.worktrees/` in `<common>/info/exclude` unless git ignores the folder already.
    pub fn exclude(w: *Worktrees) Error!void {
        const a = w.arena;
        const io = w.git.io;
        const ignored = try w.git.exec(a, w.main, &.{ "check-ignore", "-q", folder ++ "/" }, .read, &.{ 0, 1 });
        if (ignored.code == 0) return;
        const info = try std.fs.path.join(a, &.{ w.common, "info" });
        std.Io.Dir.cwd().createDirPath(io, info) catch |e| switch (e) {
            error.Canceled => return error.Canceled,
            else => return w.git.fail(try std.fmt.allocPrint(a, "{s} cannot be made: {t}", .{ info, e })),
        };
        const path = try std.fs.path.join(a, &.{ info, "exclude" });
        const old: []const u8 = shared.regular_file.readAlloc(io, path, a, max_exclude_bytes) catch |e| switch (e) {
            error.FileNotFound => "",
            error.OutOfMemory, error.Canceled => |x| return x,
            else => return w.git.fail(try std.fmt.allocPrint(a, "{s} cannot be read: {t}", .{ path, e })),
        };
        const sep: []const u8 = if (old.len > 0 and old[old.len - 1] != '\n') "\n" else "";
        std.Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = try std.mem.concat(a, u8, &.{ old, sep, exclude_line, "\n" }) }) catch |e| switch (e) {
            error.Canceled => return error.Canceled,
            else => return w.git.fail(try std.fmt.allocPrint(a, "{s} cannot be written: {t}", .{ path, e })),
        };
    }

    /// R31: the entries of `git worktree list` that are cx's, `missing` or `clean`.
    fn entries(w: *Worktrees) Error![]Listed {
        const a = w.arena;
        const out = try w.git.run(a, w.main, &.{ "worktree", "list", "--porcelain" }, .read);
        const all = porcelain.parse(a, out) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.TooLarge => return w.git.fail("git worktree wrote more than 1 MiB"),
        };
        const dir = try std.fs.path.join(a, &.{ w.main, folder });
        var list_: std.ArrayList(Listed) = .empty;
        for (all) |e| {
            if (!std.mem.eql(u8, std.fs.path.dirnamePosix(e.path) orelse continue, dir)) continue;
            const name = std.fs.path.basename(e.path);
            if (!names.valid(name)) continue;
            if (!std.mem.startsWith(u8, e.branch, branch_prefix) or !std.mem.eql(u8, e.branch[branch_prefix.len..], name)) continue;
            const gone = e.prunable or !try w.exists(e.path);
            try list_.append(a, .{ .name = name, .branch = e.branch["refs/heads/".len..], .path = e.path, .state = if (gone) .missing else .clean });
        }
        return list_.items;
    }

    fn changesOf(w: *Worktrees, l: Listed) Error!Changes {
        const a = w.arena;
        const status = try w.git.run(a, l.path, &.{ "status", "--porcelain=v1", "--untracked-files=all" }, .read);
        var files: std.ArrayList([]const u8) = .empty;
        var lines = std.mem.splitScalar(u8, status, '\n');
        while (lines.next()) |line| if (line.len > 0) try files.append(a, line);
        return .{ .files = files.items, .commits = try w.commitsOf(l) };
    }

    /// R31: the commits on the branch since its base; without one, those that no other local
    /// branch has.
    fn commitsOf(w: *Worktrees, l: Listed) Error!u64 {
        const a = w.arena;
        const ref = try std.fmt.allocPrint(a, "refs/heads/{s}", .{l.branch});
        const out = if (try w.baseOf(l.path)) |base|
            try w.git.run(a, w.main, &.{ "rev-list", "--count", try std.fmt.allocPrint(a, "{s}..{s}", .{ base, ref }) }, .read)
        else
            try w.git.run(a, w.main, &.{ "rev-list", "--count", ref, "--not", try std.fmt.allocPrint(a, "--exclude={s}", .{l.branch}), "--branches" }, .read);
        return std.fmt.parseInt(u64, std.mem.trim(u8, out, " \r\n"), 10) catch return w.git.fail("git rev-list gave no count");
    }

    /// The commit in the worktree's `cx-base`; null without one that is a whole hex id.
    fn baseOf(w: *Worktrees, path: []const u8) Error!?[]const u8 {
        const entry = try w.entryOf(path) orelse return null;
        const text = try w.readSmall(try std.fs.path.join(w.arena, &.{ entry, base_file })) orelse return null;
        const id = std.mem.trimEnd(u8, text, "\r\n");
        if (id.len != 40 and id.len != 64) return null;
        for (id) |c| if (!std.ascii.isHex(c)) return null;
        return id;
    }

    /// The folder `<common>/worktrees/<id>` whose `gitdir` file names `<path>/.git`.
    fn entryOf(w: *Worktrees, path: []const u8) Error!?[]const u8 {
        const a = w.arena;
        const io = w.git.io;
        const top = try std.fs.path.join(a, &.{ w.common, "worktrees" });
        const want = try std.fs.path.join(a, &.{ path, ".git" });
        var dir = std.Io.Dir.cwd().openDir(io, top, .{ .iterate = true }) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => return null,
        };
        defer dir.close(io);
        var it = dir.iterate();
        var seen: usize = 0;
        while (it.next(io) catch |err| switch (err) {
            error.Canceled => return error.Canceled,
            else => return null,
        }) |ent| {
            seen += 1;
            if (seen > max_entries) return null;
            if (ent.kind != .directory and ent.kind != .unknown) continue;
            const entry = try std.fs.path.join(a, &.{ top, ent.name });
            const text = try w.readSmall(try std.fs.path.join(a, &.{ entry, "gitdir" })) orelse continue;
            if (std.mem.eql(u8, std.mem.trimEnd(u8, text, "\r\n"), want)) return entry;
        }
        return null;
    }

    /// R28: the first of `<n>`, `<n>-2` … `<n>-50` whose folder and branch are both free.
    fn freeName(w: *Worktrees, requested: []const u8) Error![]const u8 {
        const a = w.arena;
        var base_buf: [names.max_len]u8 = undefined;
        const base = names.sanitize(&base_buf, requested);
        const taken = try w.cxBranches();
        var i: u32 = 1;
        while (i <= names.max_tries) : (i += 1) {
            var buf: [names.max_len]u8 = undefined;
            const n = names.candidate(&buf, base, i);
            if (contains(taken, n)) continue;
            if (try w.exists(try std.fs.path.join(a, &.{ w.main, folder, n }))) continue;
            return try a.dupe(u8, n);
        }
        return w.git.fail(try std.fmt.allocPrint(a, "no free worktree name: {s} and {s}-2 to {s}-{d} are taken", .{ base, base, base, names.max_tries }));
    }

    /// The `<n>` of every branch `cx/<n>`.
    fn cxBranches(w: *Worktrees) Error![]const []const u8 {
        const out = try w.git.run(w.arena, w.main, &.{ "for-each-ref", "--format=%(refname)", branch_prefix }, .read);
        var list_: std.ArrayList([]const u8) = .empty;
        var lines = std.mem.splitScalar(u8, out, '\n');
        while (lines.next()) |l| if (std.mem.startsWith(u8, l, branch_prefix)) try list_.append(w.arena, l[branch_prefix.len..]);
        return list_.items;
    }

    /// Whether anything is at `path`, a link to nothing too; true when that cannot be told.
    fn exists(w: *Worktrees, path: []const u8) Error!bool {
        _ = std.Io.Dir.cwd().statFile(w.git.io, path, .{ .follow_symlinks = false }) catch |e| switch (e) {
            error.Canceled => return error.Canceled,
            error.FileNotFound => return false,
            else => return true,
        };
        return true;
    }

    /// A regular file of at most 4 KiB; null when it is missing or not that.
    fn readSmall(w: *Worktrees, path: []const u8) Error!?[]const u8 {
        return shared.regular_file.readAlloc(w.git.io, path, w.arena, max_small_bytes) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Canceled => return error.Canceled,
            else => return null,
        };
    }

    fn noSuch(w: *Worktrees, name: []const u8) error{OutOfMemory}![]const u8 {
        return std.fmt.allocPrint(w.arena, "no cx worktree named {s}", .{try shared.sanitize.line(w.arena, name)});
    }
};

fn contains(list: []const []const u8, s: []const u8) bool {
    for (list) |x| if (std.mem.eql(u8, x, s)) return true;
    return false;
}
```

- [ ] **Step 4: Run the tests**

Run: `zig build test -Dtest-filter="M3b R2" --summary all && zig build test -Dtest-filter="M3b R30: hooks" --summary all && zig build test -Dtest-filter="M3b R31" --summary all`
Expected: PASS.

Run: `bash scripts/check-boundaries.sh && wc -l src/vcs/worktrees.zig src/vcs/worktrees_test.zig src/vcs/vcs.zig`
Expected: exit 0; about 330, 190 and 35 lines.

- [ ] **Step 5: Run the whole check**

Run: `task fmt && task ci`
Expected: exit 0.

- [ ] **Step 6: Commit**

```bash
git add src/vcs/worktrees.zig src/vcs/worktrees_test.zig src/vcs/vcs.zig
git commit -m "feat(vcs): Worktrees: create, list, changes and remove in <main>/.worktrees on cx/<name>

Claude-Session: https://claude.ai/code/session_013kg9L3isTJdk8x68gw6yuv"
```

---

### Task 6: `cx worktree`

**Implements:** R33; R28 (`create` without a name uses `task`); R29 (e2e from inside `.worktrees/x`, `cx-base`); R30 (a repository with `core.sshCommand` refused through the real safety check)

**Files:**
- Create: `src/cli/worktree_cmd.zig`
- Modify: `src/cli/cli.zig`: `worktree_cmd`, the dispatch in `run`, the test block
- Modify: `src/cli/help.zig`: `text`, the test "help names every M1a subcommand"
- Create: `tests/e2e/worktrees.zig`
- Modify: `tests/e2e/harness.zig`: `Project.runIn`, `runArgv`
- Modify: `tests/e2e/e2e.zig`: import `worktrees.zig`
- Test: `src/cli/worktree_cmd.zig`, `tests/e2e/worktrees.zig`

**Interfaces:**
- Consumes:
  - `vcs.Git`, `vcs.Worktrees.open`/`create`/`list`/`remove`, `vcs.Listed`, `vcs.unsafe_text`, `vcs.testing.TestRepo` (Tasks 3, 5);
  - `tools.git_files.checkAt` (Task 1);
  - `shared.paths.cwdAlloc(gpa, io) ![:0]u8` and `shared.paths.projectRoot(gpa, io, cwd_abs) ![]u8`;
  - `shared.sanitize.visible`;
  - `std.Io.Writer.splatByteAll(byte, n)`;
  - the harness's `Project.init`, `.run`, `.runRaw`, `.writeFile`, `.readFile`, `.fileExists`, `.env`, `.tmp`, `.repo`, `.arena`.
- Produces:
  - `cli.worktree_cmd.usage_text`;
  - `cli.worktree_cmd.Cmd = union(enum) { list, create: ?[]const u8, remove: struct { name: []const u8, force: bool } }`;
  - `cli.worktree_cmd.parse(args) ?Cmd`;
  - `cli.worktree_cmd.run(init, args, out, err) !u8`;
  - `cli.worktree_cmd.runIn(gpa, io, env, cwd, cmd, out, err) !u8`;
  - `harness.Project.runIn(dir, args, stdin) !Result`.

**Know this first:**
- `cli.run` collects a subcommand's arguments with `collectArgs(…, max_args)`. It prints a command's error as `cx: {t}`, so `worktree_cmd` prints its own `cx: <message>` and returns 1.
- `projectRoot` finds the nearest folder with a `.git`. Inside `.worktrees/x` that is the worktree (its `.git` file), and `Worktrees.open` finds the main folder from there.
- The e2e harness makes `repo/.git` an empty folder and copies only `PATH`. `gitRepo` below replaces that folder with a real repository and puts git's settings and the commit identity in the run's environment. The harness's temp folder is inside this checkout, so every e2e test that runs `cx worktree … create` or `remove` must call `gitRepo` first. Without a `.git` in `repo`, cx would find this checkout's.
- The help stays within 80 columns (its own test).

- [ ] **Step 1: Write the failing tests**

Create `src/cli/worktree_cmd.zig`:

```zig
//! `cx worktree list | create [name] | remove <name> [--force]` (M3b R33).
const std = @import("std");
const shared = @import("../shared/shared.zig");
const vcs = @import("../vcs/vcs.zig");

const Out = struct { code: u8, out: []const u8, err: []const u8 };

/// As `cx worktree <args>` would run in `cwd`.
fn runCmd(a: std.mem.Allocator, env: *const std.process.Environ.Map, cwd: []const u8, args: []const []const u8) !Out {
    var out: std.Io.Writer.Allocating = .init(a);
    var err: std.Io.Writer.Allocating = .init(a);
    const cmd = parse(args) orelse {
        try err.writer.writeAll(usage_text);
        return .{ .code = 1, .out = "", .err = err.written() };
    };
    const code = try runIn(std.testing.allocator, std.testing.io, env, cwd, cmd, &out.writer, &err.writer);
    return .{ .code = code, .out = out.written(), .err = err.written() };
}

test "M3b R33: wrong arguments" {
    for ([_][]const []const u8{ &.{}, &.{"frob"}, &.{ "list", "x" }, &.{ "create", "a", "b" }, &.{ "create", "--force" }, &.{"remove"}, &.{ "remove", "--force", "x" }, &.{ "remove", "x", "-f" }, &.{ "remove", "x", "--force", "y" } }) |args| {
        try std.testing.expectEqual(null, parse(args));
    }
    try std.testing.expectEqualDeep(Cmd{ .remove = .{ .name = "x", .force = true } }, parse(&.{ "remove", "x", "--force" }).?);
    try std.testing.expectEqualDeep(Cmd{ .remove = .{ .name = "x", .force = false } }, parse(&.{ "remove", "x" }).?);
    try std.testing.expectEqualDeep(Cmd{ .create = null }, parse(&.{"create"}).?);
    try std.testing.expectEqualDeep(Cmd{ .create = "Fix it" }, parse(&.{ "create", "Fix it" }).?);
    try std.testing.expectEqualDeep(@as(Cmd, .list), parse(&.{"list"}).?);
    try std.testing.expectEqualStrings("usage: cx worktree list | create [name] | remove <name> [--force]\n", usage_text);
}

test "M3b R28, R30, R33: create, list and remove, through cx's own safety check" {
    const t = try vcs.testing.TestRepo.init(true);
    defer t.deinit();
    const a = t.arena.allocator();
    const fix = try t.path("repo/.worktrees/fix-it");
    const task = try t.path("repo/.worktrees/task");
    const made = try runCmd(a, &t.env, t.root, &.{ "create", "Fix it" });
    try std.testing.expectEqual(@as(u8, 0), made.code);
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(a, "{s}\n", .{fix}), made.out);
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(a, "{s}\n", .{task}), (try runCmd(a, &t.env, t.root, &.{"create"})).out);
    const listed = try runCmd(a, &t.env, t.root, &.{"list"});
    try std.testing.expectEqual(@as(u8, 0), listed.code);
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(a, "fix-it  cx/fix-it  {s}  clean\ntask    cx/task    {s}    clean\n", .{ fix, task }), listed.out);
    try t.sh(fix, "echo x > new.txt");
    const refused = try runCmd(a, &t.env, t.root, &.{ "remove", "fix-it" });
    try std.testing.expectEqual(@as(u8, 1), refused.code);
    try std.testing.expectEqualStrings("cx: worktree fix-it has 1 changed files and 0 new commits; pass --force to remove it\n", refused.err);
    for ([_][]const []const u8{ &.{ "remove", "fix-it", "--force" }, &.{ "remove", "task" } }) |args| {
        const r = try runCmd(a, &t.env, t.root, args);
        try std.testing.expectEqual(@as(u8, 0), r.code);
        try std.testing.expectEqualStrings("", r.out);
        try std.testing.expectEqualStrings("", r.err);
    }
    try std.testing.expectEqualStrings("no cx worktrees\n", (try runCmd(a, &t.env, t.root, &.{"list"})).out);
    // R30: settings that could make git start a program.
    try t.sh(t.root, "git config core.sshCommand x");
    const unsafe = try runCmd(a, &t.env, t.root, &.{"list"});
    try std.testing.expectEqual(@as(u8, 1), unsafe.code);
    try std.testing.expectEqualStrings("cx: " ++ vcs.unsafe_text ++ "\n", unsafe.err);
}

test "M3b R33: outside a git repository" {
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    // The test's temporary folder is inside this repository's checkout, so this one is made in
    // /tmp; skipped when that has a .git above it too.
    var rnd: [8]u8 = undefined;
    io.random(&rnd);
    const name = try std.fmt.allocPrint(a, "cx-worktree-{x}", .{rnd});
    var sys_tmp = std.Io.Dir.openDirAbsolute(io, "/tmp", .{}) catch return error.SkipZigTest;
    defer sys_tmp.close(io);
    try sys_tmp.createDirPath(io, name);
    defer sys_tmp.deleteTree(io, name) catch {};
    const dir = try sys_tmp.realPathFileAlloc(io, name, a);
    if (!std.mem.eql(u8, try shared.paths.projectRoot(a, io, dir), dir)) return error.SkipZigTest;
    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    try env.put("PATH", "/usr/bin:/bin:/opt/homebrew/bin:/usr/local/bin");
    for ([_][]const []const u8{ &.{"list"}, &.{ "create", "x" }, &.{ "remove", "x" } }) |args| {
        const r = try runCmd(a, &env, dir, args);
        try std.testing.expectEqual(@as(u8, 1), r.code);
        try std.testing.expectEqualStrings("cx: not in a git repository\n", r.err);
        try std.testing.expectEqualStrings("", r.out);
    }
}
```

In `src/cli/cli.zig`, replace:

```zig
pub const agent_cmd = @import("agent_cmd.zig");
```

with:

```zig
pub const agent_cmd = @import("agent_cmd.zig");
pub const worktree_cmd = @import("worktree_cmd.zig");
```

and replace:

```zig
    _ = @import("agent_cmd.zig");
}
```

with:

```zig
    _ = @import("agent_cmd.zig");
    _ = @import("worktree_cmd.zig");
}
```

In `src/cli/help.zig`, replace:

```zig
    for ([_][]const u8{ "cx ask", "cx auth login", "cx auth list", "cx auth logout", "cx agent list", "--yes", "--mode", "/mode", "/permissions", "--json", "--continue", "--resume" }) |needle| {
```

with:

```zig
    for ([_][]const u8{ "cx ask", "cx auth login", "cx auth list", "cx auth logout", "cx agent list", "cx worktree list", "cx worktree create [name]", "cx worktree remove <name> [--force]", "--yes", "--mode", "/mode", "/permissions", "--json", "--continue", "--resume" }) |needle| {
```

Create `tests/e2e/worktrees.zig`:

```zig
//! M3b phase 3 on the built binary: `cx worktree` in a real temp repository.
const std = @import("std");
const H = @import("harness.zig");

const expect = std.testing.expect;
const io = std.testing.io;

fn contains(hay: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, hay, needle) != null;
}

/// Makes the project a git repository with one commit. The harness copies only a few variables, so git's
/// settings and the commit's author are in the run's environment.
pub fn gitRepo(p: *H.Project) !void {
    for ([_][2][]const u8{
        .{ "HOME", p.base },
        .{ "GIT_CONFIG_GLOBAL", "/dev/null" },
        .{ "GIT_CONFIG_NOSYSTEM", "1" },
        .{ "GIT_AUTHOR_NAME", "a" },
        .{ "GIT_AUTHOR_EMAIL", "a@example.invalid" },
        .{ "GIT_COMMITTER_NAME", "a" },
        .{ "GIT_COMMITTER_EMAIL", "a@example.invalid" },
    }) |v| try p.env.put(v[0], v[1]);
    try p.tmp.dir.deleteTree(io, "repo/.git");
    const r = try p.runRaw(&.{ "/bin/sh", "-c", "git -c init.defaultBranch=main init -q && echo one > a && git add a && git commit -qm one" });
    if (r.code != 0) std.debug.print("{s}{s}", .{ r.stdout, r.stderr });
    try std.testing.expectEqual(@as(u8, 0), r.code);
}

test "M3b R29, R33: cx worktree create, list and remove; remove refuses a worktree with changes" {
    const p = try H.Project.init("");
    defer p.deinit();
    try gitRepo(p);
    const a = p.arena.allocator();
    const path = try std.fs.path.join(a, &.{ p.repo, ".worktrees", "x" });
    const made = try p.run(&.{ "worktree", "create", "x" }, null);
    try std.testing.expectEqual(@as(u8, 0), made.code);
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(a, "{s}\n", .{path}), made.stdout);
    const listed = try p.run(&.{ "worktree", "list" }, null);
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(a, "x  cx/x  {s}  clean\n", .{path}), listed.stdout);
    try p.writeFile(".worktrees/x/new.txt", "x");
    const refused = try p.run(&.{ "worktree", "remove", "x" }, null);
    try std.testing.expectEqual(@as(u8, 1), refused.code);
    try std.testing.expectEqualStrings("cx: worktree x has 1 changed files and 0 new commits; pass --force to remove it\n", refused.stderr);
    try expect(contains((try p.run(&.{ "worktree", "list" }, null)).stdout, "  changes\n"));
    const removed = try p.run(&.{ "worktree", "remove", "x", "--force" }, null);
    try std.testing.expectEqual(@as(u8, 0), removed.code);
    try std.testing.expectEqualStrings("", removed.stdout);
    try expect(!try p.fileExists(".worktrees/x"));
    try std.testing.expectEqualStrings("no cx worktrees\n", (try p.run(&.{ "worktree", "list" }, null)).stdout);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, try p.readFile(".git/info/exclude"), "/.worktrees/\n"));
}

test "M3b R29: cx worktree create and list from inside .worktrees/x use the main folder" {
    const p = try H.Project.init("");
    defer p.deinit();
    try gitRepo(p);
    const a = p.arena.allocator();
    try std.testing.expectEqual(@as(u8, 0), (try p.run(&.{ "worktree", "create", "x" }, null)).code);
    const inside = try std.fs.path.join(a, &.{ p.repo, ".worktrees", "x" });
    const made = try p.runIn(inside, &.{ "worktree", "create", "y" }, null);
    try std.testing.expectEqual(@as(u8, 0), made.code);
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(a, "{s}\n", .{try std.fs.path.join(a, &.{ p.repo, ".worktrees", "y" })}), made.stdout);
    const listed = try p.runIn(inside, &.{ "worktree", "list" }, null);
    try expect(contains(listed.stdout, "x  cx/x  ") and contains(listed.stdout, "y  cx/y  "));
    try expect(!try p.fileExists(".worktrees/x/.worktrees"));
    // R29: each records the commit it was made from.
    const head = try p.runRaw(&.{ "git", "rev-parse", "HEAD" });
    for ([_][]const u8{ ".git/worktrees/x/cx-base", ".git/worktrees/y/cx-base" }) |f| try std.testing.expectEqualStrings(head.stdout, try p.readFile(f));
}

test "M3b R33: a wrong argument prints the usage" {
    const p = try H.Project.init("");
    defer p.deinit();
    for ([_][]const []const u8{ &.{"worktree"}, &.{ "worktree", "frob" }, &.{ "worktree", "remove" }, &.{ "worktree", "list", "x" } }) |args| {
        const r = try p.run(args, null);
        try std.testing.expectEqual(@as(u8, 1), r.code);
        try std.testing.expectEqualStrings("usage: cx worktree list | create [name] | remove <name> [--force]\n", r.stderr);
    }
}
```

In `tests/e2e/harness.zig`, replace:

```zig
    fn runArgv(p: *Project, argv: []const []const u8, stdin: ?[]const u8) !Result {
```

with:

```zig
    /// `run` with `dir` (absolute) as the folder cx runs in.
    pub fn runIn(p: *Project, dir: []const u8, args: []const []const u8, stdin: ?[]const u8) !Result {
        return p.runArgvIn(dir, try p.argvWithBin(args), stdin);
    }

    fn runArgv(p: *Project, argv: []const []const u8, stdin: ?[]const u8) !Result {
        return p.runArgvIn(p.repo, argv, stdin);
    }

    fn runArgvIn(p: *Project, cwd: []const u8, argv: []const []const u8, stdin: ?[]const u8) !Result {
```

and replace (inside `runArgvIn`; the block with `.argv = argv,` is the only one of its kind):

```zig
        var child = try std.process.spawn(io, .{
            .argv = argv,
            .cwd = .{ .path = p.repo },
```

with:

```zig
        var child = try std.process.spawn(io, .{
            .argv = argv,
            .cwd = .{ .path = cwd },
```

In `tests/e2e/e2e.zig`, replace:

```zig
    _ = @import("tasks.zig");
}
```

with:

```zig
    _ = @import("tasks.zig");
    _ = @import("worktrees.zig");
}
```

- [ ] **Step 2: Run the tests to see them fail**

Run: `zig build test -Dtest-filter="M3b R33" --summary all`
Expected: FAIL to compile: `use of undeclared identifier 'parse'`.

- [ ] **Step 3: Write the code**

In `src/cli/worktree_cmd.zig`, replace:

```zig
//! `cx worktree list | create [name] | remove <name> [--force]` (M3b R33).
const std = @import("std");
const shared = @import("../shared/shared.zig");
const vcs = @import("../vcs/vcs.zig");
```

with:

```zig
//! `cx worktree list | create [name] | remove <name> [--force]` (M3b R33): cx's worktrees of the
//! repository of the folder cx runs in. No network, no credentials, no config.
const std = @import("std");
const shared = @import("../shared/shared.zig");
const tools = @import("../tools/tools.zig");
const vcs = @import("../vcs/vcs.zig");

pub const usage_text = "usage: cx worktree list | create [name] | remove <name> [--force]\n";

pub const Cmd = union(enum) {
    list,
    /// Null: `task`.
    create: ?[]const u8,
    remove: struct { name: []const u8, force: bool },
};

/// Null for a wrong argument. A first argument that starts with `-` is not a name.
pub fn parse(args: []const []const u8) ?Cmd {
    if (args.len == 0) return null;
    const rest = args[1..];
    if (std.mem.eql(u8, args[0], "list")) return if (rest.len == 0) .list else null;
    if (std.mem.eql(u8, args[0], "create")) {
        if (rest.len == 0) return .{ .create = null };
        if (rest.len == 1 and !isFlag(rest[0])) return .{ .create = rest[0] };
        return null;
    }
    if (std.mem.eql(u8, args[0], "remove")) {
        if (rest.len == 0 or isFlag(rest[0])) return null;
        if (rest.len == 1) return .{ .remove = .{ .name = rest[0], .force = false } };
        if (rest.len == 2 and std.mem.eql(u8, rest[1], "--force")) return .{ .remove = .{ .name = rest[0], .force = true } };
        return null;
    }
    return null;
}

fn isFlag(arg: []const u8) bool {
    return arg.len > 0 and arg[0] == '-';
}

pub fn run(init: std.process.Init, args: []const []const u8, out: *std.Io.Writer, err: *std.Io.Writer) !u8 {
    const cmd = parse(args) orelse {
        try err.writeAll(usage_text);
        return 1;
    };
    const cwd = try shared.paths.cwdAlloc(init.gpa, init.io);
    defer init.gpa.free(cwd);
    return runIn(init.gpa, init.io, init.environ_map, cwd, cmd, out, err);
}

/// `cmd` for the repository of `cwd`. 1 with `cx: <message>` for anything R28–R31 refuse.
pub fn runIn(gpa: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, cwd: []const u8, cmd: Cmd, out: *std.Io.Writer, err: *std.Io.Writer) !u8 {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try shared.paths.projectRoot(a, io, cwd);
    // No credentials are loaded here: git's arguments hold none, so there is nothing to redact.
    var git: vcs.Git = .{ .gpa = gpa, .io = io, .env = env, .safe = tools.git_files.checkAt };
    act(a, &git, root, cmd, out) catch |e| switch (e) {
        error.Failed, error.NotARepository => {
            try err.print("cx: {s}\n", .{git.why});
            return 1;
        },
        else => |x| return x,
    };
    try out.flush();
    return 0;
}

fn act(a: std.mem.Allocator, git: *vcs.Git, root: []const u8, cmd: Cmd, out: *std.Io.Writer) !void {
    var w = try vcs.Worktrees.open(a, git, root);
    switch (cmd) {
        .list => try printList(a, out, try w.list()),
        .create => |name| try out.print("{s}\n", .{try shared.sanitize.visible(a, (try w.create(name orelse "task")).path)}),
        .remove => |r| try w.remove(r.name, r.force),
    }
}

/// R33: `<name>  cx/<name>  <path>  <state>`, the first three columns padded.
fn printList(a: std.mem.Allocator, out: *std.Io.Writer, rows: []const vcs.Listed) !void {
    if (rows.len == 0) return out.writeAll("no cx worktrees\n");
    const paths = try a.alloc([]const u8, rows.len);
    var name_w: usize = 0;
    var branch_w: usize = 0;
    var path_w: usize = 0;
    for (rows, paths) |r, *p| {
        p.* = try shared.sanitize.visible(a, r.path);
        name_w = @max(name_w, r.name.len);
        branch_w = @max(branch_w, r.branch.len);
        path_w = @max(path_w, p.*.len);
    }
    for (rows, paths) |r, p| {
        try pad(out, r.name, name_w);
        try pad(out, r.branch, branch_w);
        try pad(out, p, path_w);
        try out.print("{s}\n", .{@tagName(r.state)});
    }
}

/// `text`, spaces up to `width`, and two more.
fn pad(out: *std.Io.Writer, text: []const u8, width: usize) !void {
    try out.writeAll(text);
    try out.splatByteAll(' ', width - text.len + 2);
}
```

In `src/cli/cli.zig`, replace:

```zig
    const is_agent = std.mem.eql(u8, first, "agent");
    if (is_auth or is_agent or std.mem.eql(u8, first, "ask")) {
        // `ask` prompt words are capped by bytes (`parseAskArgs`); this count cap is set
        // so that the byte cap always binds first.
        const cap: usize = if (is_auth or is_agent) max_args else max_ask_args;
```

with:

```zig
    const is_agent = std.mem.eql(u8, first, "agent");
    const is_worktree = std.mem.eql(u8, first, "worktree");
    if (is_auth or is_agent or is_worktree or std.mem.eql(u8, first, "ask")) {
        // `ask` prompt words are capped by bytes (`parseAskArgs`); this count cap is set
        // so that the byte cap always binds first.
        const cap: usize = if (is_auth or is_agent or is_worktree) max_args else max_ask_args;
```

and replace:

```zig
        const cmd = if (is_auth) &auth_cmd.run else if (is_agent) &agent_cmd.run else &ask_cmd.run;
```

with:

```zig
        const cmd = if (is_auth) &auth_cmd.run else if (is_agent) &agent_cmd.run else if (is_worktree) &worktree_cmd.run else &ask_cmd.run;
```

In `src/cli/help.zig`, replace:

```zig
    \\  cx agent list                 List the agents and where they come from
```

with:

```zig
    \\  cx agent list                 List the agents and where they come from
    \\  cx worktree list              List cx's git worktrees
    \\  cx worktree create [name]     Make a worktree on a new branch cx/<name>
    \\  cx worktree remove <name> [--force]
    \\                                Remove a worktree and its branch
```

- [ ] **Step 4: Run the tests**

Run: `zig build test -Dtest-filter="M3b R33" --summary all && zig build test -Dtest-filter="help" --summary all && zig build test -Dtest-filter="80 columns" --summary all`
Expected: PASS. If `cx-worktree-…` in `/tmp` has a `.git` above it, the outside test is skipped.

Run: `zig build && task test:e2e`
Expected: PASS, the three `worktrees.zig` tests among them.

Run: `bash scripts/check-boundaries.sh && wc -l src/cli/worktree_cmd.zig src/cli/cli.zig src/cli/help.zig tests/e2e/worktrees.zig tests/e2e/harness.zig`
Expected: exit 0; about 230, 140, 75, 95 and 368 lines.

- [ ] **Step 5: Run the whole check**

Run: `task fmt && task ci`
Expected: exit 0.

- [ ] **Step 6: Commit**

```bash
git add src/cli/worktree_cmd.zig src/cli/cli.zig src/cli/help.zig tests/e2e/worktrees.zig tests/e2e/harness.zig tests/e2e/e2e.zig
git commit -m "feat(cli): cx worktree list, create and remove

Claude-Session: https://claude.ai/code/session_013kg9L3isTJdk8x68gw6yuv"
```

---

### Task 7: A worktree's places for a turn, and the worktree in a child's meta

**Implements:** R32 (the child's permission decisions and prompt treat the worktree as the project; the meta records the worktree)

**Files:**
- Modify: `src/session/store.zig`: `Meta`, `ChildOf`, `createChild`, new `createChildIn`, `make`
- Modify: `src/session/session.zig`: export `ChildOf`
- Modify: `src/agent/gate.zig`: `Extra.places`, `judge`, `policyWith`
- Modify: `src/agent/loop.zig`: `Turn.places`, the `prompt.build` call in `runTurnShown`, `judge`
- Test: `src/session/store_children_test.zig`, `src/agent/loop_agent_test.zig`

**Interfaces:**
- Consumes: `permissions.patterns.Places{ root, real_root, home, real_home, root_unknown, home_unknown, skill_roots }`; `tools.targets.places(arena, io, env, root) !Places`; `tools.targets.collect(ctx, at: Places, tool, call)`; `permissions.State.policy(arena)` (its `places`); `LoopHarness` (`init`, `turn`, `root`, `tmp`, `io`, `env`, `history_arena`, `permissions.setMode`, `surface_state.decision`, `surface_state.asks`).
- Produces:
  - `session.Meta.worktree: []const u8 = ""` and `session.Meta.worktree_path: []const u8 = ""`;
  - `session.ChildOf{ parent, agent, title, worktree: []const u8 = "", worktree_path: []const u8 = "" }`;
  - `session.Store.createChildIn(project_root, model, child: ChildOf) !*Session`;
  - `agent.gate.Extra.places: ?permissions.patterns.Places = null`;
  - `agent.Turn.places: ?permissions.patterns.Places = null`.

**Know this first:**
- `gate.judge` copies `state.policy(arena)`, which holds `state.places`, then sets `skill_roots`. It collects targets with `state.places`. A non-null `Extra.places` replaces both. The `skill_roots` are still set after it.
- `search_tools` reads the places from `ctx.policy`, so `glob` and `grep` follow too.
- `Conversation` rewrites a session's meta from the meta it read, so fields added to `Meta` survive (`runtime/conversation.zig` `readMeta`).
- Without `Turn.places`, `../../main.txt` from `repo/.worktrees/x` is `repo/main.txt`, inside the project, and `accept-edits` writes it without a question. With the worktree's places it is outside the project, and the write asks.

- [ ] **Step 1: Write the failing tests**

Add to the end of `src/session/store_children_test.zig`:

```zig
test "M3b R32: a child's meta keeps its worktree" {
    var f = try Fixture.init();
    defer f.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const p = try f.parent(a, "/p");
    const s = try f.store.createChildIn("/p", "fake/small", .{ .parent = p, .agent = "general", .title = "Fix", .worktree = "fix", .worktree_path = "/p/.worktrees/fix" });
    const id = try a.dupe(u8, s.id);
    s.close();
    const m = (try f.store.childMeta(a, "/p", id)).?;
    try std.testing.expectEqualStrings("fix", m.worktree);
    try std.testing.expectEqualStrings("/p/.worktrees/fix", m.worktree_path);
    try std.testing.expectEqualStrings(p, m.parent);
    try std.testing.expectEqualStrings("Fix", m.title);
    // A child without one has none.
    const c = try f.child(a, "/p", p, "explore");
    const plain = (try f.store.childMeta(a, "/p", c)).?;
    try std.testing.expectEqualStrings("", plain.worktree);
    try std.testing.expectEqualStrings("", plain.worktree_path);
}
```

Add to the end of `src/agent/loop_agent_test.zig`:

```zig
test "M3b R32: a turn with places of its own is judged by them" {
    // `../../main.txt` from the worktree is in the parent's project, outside the worktree.
    const script = "{\"tool_calls\":[{\"name\":\"write\",\"args\":{\"path\":\"in.txt\",\"content\":\"x\"}},{\"name\":\"write\",\"args\":{\"path\":\"../../main.txt\",\"content\":\"x\"}}]}\n{\"text\":\"done\"}\n";
    const h = try LoopHarness.init(script, 10, tools.builtin(&.{}));
    defer h.deinit();
    try h.tmp.dir.createDirPath(h.io, "repo/.worktrees/x");
    h.permissions.setMode(.accept_edits);
    h.surface_state.decision = .deny;
    const a = h.history_arena.allocator();
    const wt = try std.fs.path.join(a, &.{ h.root, ".worktrees", "x" });
    const t = h.turn();
    t.root = wt;
    t.cwd = wt;
    t.places = try tools.targets.places(a, h.io, &h.env, wt);
    _ = try loop.runTurn(t, "go");
    // In the worktree: written without a question. In the main folder: asked, and denied.
    try std.testing.expectEqual(@as(u32, 1), h.surface_state.asks);
    try h.tmp.dir.access(h.io, "repo/.worktrees/x/in.txt", .{});
    try std.testing.expectError(error.FileNotFound, h.tmp.dir.access(h.io, "repo/main.txt", .{}));
}
```

- [ ] **Step 2: Run the tests to see them fail**

Run: `zig build test -Dtest-filter="M3b R32" --summary all`
Expected: FAIL to compile: `no field or member function named 'createChildIn' in 'store.Store'` and `no field named 'places' in struct 'loop.Turn'`.

- [ ] **Step 3: Write the code**

In `src/session/store.zig`, replace:

```zig
pub const Meta = struct { id: []const u8, project_root: []const u8, created_ms: i64, updated_ms: i64, title: []const u8 = "", model: []const u8 = "", agent: []const u8 = "", parent: []const u8 = "" };
```

with:

```zig
/// `worktree` and `worktree_path`: the name and folder of a task's worktree (M3b R32).
pub const Meta = struct { id: []const u8, project_root: []const u8, created_ms: i64, updated_ms: i64, title: []const u8 = "", model: []const u8 = "", agent: []const u8 = "", parent: []const u8 = "", worktree: []const u8 = "", worktree_path: []const u8 = "" };
```

and replace:

```zig
/// What a child session records besides a session's usual fields.
const ChildOf = struct { parent: []const u8, agent: []const u8, title: []const u8 };
```

with:

```zig
/// What a child session records besides a session's usual fields.
pub const ChildOf = struct { parent: []const u8, agent: []const u8, title: []const u8, worktree: []const u8 = "", worktree_path: []const u8 = "" };
```

and replace:

```zig
    pub fn createChild(self: *Store, project_root: []const u8, model: []const u8, parent: []const u8, agent: []const u8, title: []const u8) !*Session {
        return self.make(project_root, model, .{ .parent = parent, .agent = agent, .title = title });
    }
```

with:

```zig
    pub fn createChild(self: *Store, project_root: []const u8, model: []const u8, parent: []const u8, agent: []const u8, title: []const u8) !*Session {
        return self.createChildIn(project_root, model, .{ .parent = parent, .agent = agent, .title = title });
    }

    /// `createChild` with all of `ChildOf`: M3b R32's worktree too.
    pub fn createChildIn(self: *Store, project_root: []const u8, model: []const u8, child: ChildOf) !*Session {
        return self.make(project_root, model, child);
    }
```

and replace:

```zig
            meta.title = c.title;
```

with:

```zig
            meta.title = c.title;
            meta.worktree = c.worktree;
            meta.worktree_path = c.worktree_path;
```

In `src/session/session.zig`, replace:

```zig
pub const Meta = store.Meta;
```

with:

```zig
pub const Meta = store.Meta;
pub const ChildOf = store.ChildOf;
```

In `src/agent/gate.zig`, replace:

```zig
    /// The turn's agent's rules (M3b R7).
    agent_rules: []const permissions.decide.AgentRules = &.{},
};
```

with:

```zig
    /// The turn's agent's rules (M3b R7).
    agent_rules: []const permissions.decide.AgentRules = &.{},
    /// A worktree child's project (M3b R32), in place of `state.places`.
    places: ?permissions.patterns.Places = null,
};
```

and replace:

```zig
    const facts = try tools.targets.collect(ctx, state.places, tool, call);
```

with:

```zig
    const facts = try tools.targets.collect(ctx, extra.places orelse state.places, tool, call);
```

and replace:

```zig
    var p = try state.policy(arena);
    p.places.skill_roots = extra.skill_roots;
```

with:

```zig
    var p = try state.policy(arena);
    if (extra.places) |at| p.places = at;
    p.places.skill_roots = extra.skill_roots;
```

In `src/agent/loop.zig`, replace:

```zig
    /// Set on a child's turn (M3b R19, R26).
    child: ?Child = null,
};
```

with:

```zig
    /// Set on a child's turn (M3b R19, R26).
    child: ?Child = null,
    /// A worktree child's project (M3b R32): its permission decisions and prompt use these in
    /// place of `permissions.places`. Null: those.
    places: ?permissions.patterns.Places = null,
};
```

and replace (in `runTurnShown`):

```zig
.agent_rules = t.agent_rules, .places = t.permissions.places }, &t.tool_state.mounts,
```

with:

```zig
.agent_rules = t.agent_rules, .places = t.places orelse t.permissions.places }, &t.tool_state.mounts,
```

and replace (in `judge`):

```zig
        .agent_rules = t.agent_rules,
    }) catch |e| {
```

with:

```zig
        .agent_rules = t.agent_rules,
        .places = t.places,
    }) catch |e| {
```

- [ ] **Step 4: Run the tests**

Run: `zig build test -Dtest-filter="M3b R32" --summary all && zig build test -Dtest-filter="M3b R17" --summary all && zig build test -Dtest-filter="M3b R7" --summary all`
Expected: PASS.

Run: `wc -l src/session/store.zig src/agent/gate.zig src/agent/loop.zig src/agent/loop_agent_test.zig src/session/store_children_test.zig`
Expected: each under 1,450 (about 917, 908, 795, 212 and 150).

- [ ] **Step 5: Run the whole check**

Run: `task fmt && task ci`
Expected: exit 0.

- [ ] **Step 6: Commit**

```bash
git add src/session/store.zig src/session/session.zig src/agent/gate.zig src/agent/loop.zig src/session/store_children_test.zig src/agent/loop_agent_test.zig
git commit -m "feat(agent,session): a turn may be judged and prompted with places of its own; a child's meta records its worktree

Claude-Session: https://claude.ai/code/session_013kg9L3isTJdk8x68gw6yuv"
```

---

### Task 8: `worktree: true` in the runner

**Implements:** R32, R34 (phase 3: a worktree that cannot be made, or a recorded one that is gone, fails the call and the turn goes on), R35 (50 changed files in a result)

**Files:**
- Create: `src/subagent/worktree_task.zig`
- Modify: `src/subagent/runner.zig`: `Pending.tree`, `deinit`, `finished`, `prepare`, new `treeEnv` and `secretsFor`, `runChild`, `result`
- Modify: `src/subagent/task_tool.zig`: `worktree_text` and its refusal go; `resultText` gains `head`; the test "M3b R15…" (`expectChecked` with `worktree`), "M3b R16: the result for each status", the fuzz target `task_args`
- Modify: `src/subagent/subagent.zig`: export `worktree_task`, import it in the test block
- Modify: `src/subagent/runner_test.zig`: imports; the test "M3b R15, R34: refused calls…"; new tests at the end
- Modify: `src/ui/task_cards.zig`: the refused card in the test "M3b R24…" uses a phase-3 text
- Test: `src/subagent/worktree_task.zig`, `src/subagent/runner_test.zig`, `src/subagent/task_tool.zig`

**Interfaces:**
- Consumes:
  - `vcs.Git`, `vcs.Worktrees` (`open`, `create`, `find`, `changes`, `remove`), `vcs.Changes`, `vcs.Error`, `vcs.worktrees.no_commit_text`, `vcs.unsafe_text`, `vcs.testing.TestRepo`, `vcs.testing.commit` (Tasks 3, 5);
  - `tools.git_files.checkAt` (Task 1) and `tools.targets.places(arena, io, env, root) !Places`;
  - `session.Store.createChildIn`, `session.Meta.worktree`, `.worktree_path` and `agent.Turn.places` (Task 7);
  - `gateway.secrets.known(gw, arena, model_refs) error{ Canceled, OutOfMemory }![]const []const u8`;
  - `agent.Turn` fields `root`, `cwd`, `env`, `cancel: *std.atomic.Value(bool)`, `gw`, `model_ref`;
  - `tools.Context.task_canceled`.
- Produces:
  - `subagent.worktree_task.needs_repo_text = "worktree: true needs a git repository"`, `.cancelled_text`, `.max_files = 50`;
  - `subagent.worktree_task.Tree{ name, path, dirty_source = false, places: permissions.patterns.Places, secrets }`;
  - `subagent.worktree_task.Started = union(enum) { tree: Tree, refused: []const u8 }`;
  - `subagent.worktree_task.Env{ gpa, io, env, cancel, root }`;
  - `start(e, ra, a, description, secrets) error{OutOfMemory}!Started`;
  - `reopen(e, ra, a, id, name, path, secrets) error{OutOfMemory}!Started`;
  - `end(e, a, tree) error{ OutOfMemory, Canceled }![]const u8`;
  - `drop(e, tree) void`;
  - `task_tool.resultText(a, id, agent, status, err, head, final)`.

**Know this first:**
- `prepare` runs inside `runTurnShown`, which blocks `std.Io` cancels except at a few places. A cancel there stays pending, and `prepare` still recancels any `error.Canceled` it gets. The parent's cancel flag stops `git worktree add` (`Failed`: `git worktree was cancelled`), which becomes the call's refusal.
- `Runner.result` is called once for every call that `run` took: when it was cancelled before it started, when the child ended, and when it failed. `end` runs there.
- The task card reads only `status` and `error` from the head of a result (`task_cards.field`), up to the first blank line. The new lines go between those and the blank line.
- The rig's project has an empty `repo/.git`. That repository fails the safety check, so the existing test "M3b R15, R34: refused calls…" now gets `vcs.unsafe_text` for its `worktree: true` call. The new tests make the rig's project a real repository first (`gitRepo`).
- In the rig, the surface answers every question with `allow` (`RecordingSurface.decision`). So the child's `write` and `shell` run in `ask` mode.
- `prepare` for a later call runs while earlier children run, and up to 4 children end at once. Each git command first runs the safety check, which walks the folders under `.git`; a `git worktree remove` or `git branch -D` of another task deletes folders there, and the walk would fail on one that is gone. So every `start`, `reopen`, `end` and `drop` of one runner holds `Runner.tree_mutex`. The test with four tasks of one step ends them together.

- [ ] **Step 1: Write the failing tests**

Create `src/subagent/worktree_task.zig`:

```zig
//! M3b R32: the worktree of a `task` call.
const std = @import("std");
const vcs = @import("../vcs/vcs.zig");

test "M3b R32, R35: a worktree with changes stays, with at most 50 files listed; an empty one goes" {
    const t = try vcs.testing.TestRepo.init(true);
    defer t.deinit();
    const a = t.arena.allocator();
    var flag = std.atomic.Value(bool).init(false);
    const e: Env = .{ .gpa = t.gpa, .io = std.testing.io, .env = &t.env, .cancel = &flag, .root = t.root };
    const tree = (try start(e, a, a, "Many files", &.{})).tree;
    try std.testing.expectEqualStrings("many-files", tree.name);
    try std.testing.expectEqualStrings(try t.path("repo/.worktrees/many-files"), tree.path);
    try std.testing.expectEqualStrings(tree.path, tree.places.root);
    try std.testing.expect(!tree.dirty_source);
    try t.sh(tree.path, "for i in $(seq 10 61); do echo x > f$i.txt; done");
    const lines = try end(e, a, tree);
    try std.testing.expect(std.mem.startsWith(u8, lines, try std.fmt.allocPrint(a, "worktree: {s}\nbranch: cx/many-files\ncommits: 0\nchanged files:\n  ?? f10.txt\n", .{tree.path})));
    try std.testing.expect(std.mem.endsWith(u8, lines, "  ?? f59.txt\n  … 2 more\n"));
    try std.testing.expectEqual(@as(usize, 4 + 50 + 1), std.mem.count(u8, lines, "\n"));
    try std.testing.expect(t.exists("repo/.worktrees/many-files"));
    try t.sh(tree.path, "rm f*.txt");
    try std.testing.expectEqualStrings("", try end(e, a, tree));
    try std.testing.expect(!t.exists("repo/.worktrees/many-files"));
    try std.testing.expectEqualStrings("", try t.shOut(t.root, "git branch --list cx/many-files"));
}

test "M3b R32, R34: what start refuses" {
    const t = try vcs.testing.TestRepo.init(false);
    defer t.deinit();
    const a = t.arena.allocator();
    var flag = std.atomic.Value(bool).init(false);
    const e: Env = .{ .gpa = t.gpa, .io = std.testing.io, .env = &t.env, .cancel = &flag, .root = t.root };
    try std.testing.expectEqualStrings(vcs.worktrees.no_commit_text, (try start(e, a, a, "x", &.{})).refused);
    var outside = e;
    outside.root = t.base;
    try std.testing.expectEqualStrings(needs_repo_text, (try start(outside, a, a, "x", &.{})).refused);
}
```

In `src/subagent/subagent.zig`, replace:

```zig
pub const child_surface = @import("child_surface.zig");
```

with:

```zig
pub const child_surface = @import("child_surface.zig");
pub const worktree_task = @import("worktree_task.zig");
```

and replace:

```zig
    _ = @import("runner_test.zig");
}
```

with:

```zig
    _ = @import("runner_test.zig");
    _ = @import("worktree_task.zig");
}
```

In `src/subagent/task_tool.zig`, replace:

```zig
    try expectChecked(&set, "build", "{\"description\":\"d\",\"prompt\":\"Look\",\"agent\":\"explore\",\"worktree\":true}", worktree_text);
```

with:

```zig
    // M3b R32: the runner makes the worktree; the checks let it through.
    try expectChecked(&set, "build", "{\"description\":\"d\",\"prompt\":\"Look\",\"agent\":\"explore\",\"worktree\":true}", "ok explore [d]");
```

and replace:

```zig
    try T.expectEqualStrings("task_id: " ++ id ++ "\nagent: explore\nstatus: done\n\nFound it.", try resultText(a, id, "explore", .done, "", "Found it."));
    try T.expectEqualStrings("task_id: " ++ id ++ "\nagent: explore\nstatus: step limit\n\n" ++ no_final_text, try resultText(a, id, "explore", .step_limit, "", ""));
    try T.expectEqualStrings("task_id: " ++ id ++ "\nagent: explore\nstatus: failed\nerror: HTTP 500\n\n" ++ no_final_text, try resultText(a, id, "explore", .failed, "HTTP 500", " \n"));
    try T.expectEqualStrings("task_id: " ++ id ++ "\nagent: explore\nstatus: cancelled\n\npartial", try resultText(a, id, "explore", .cancelled, "", "partial"));
```

with:

```zig
    try T.expectEqualStrings("task_id: " ++ id ++ "\nagent: explore\nstatus: done\n\nFound it.", try resultText(a, id, "explore", .done, "", "", "Found it."));
    try T.expectEqualStrings("task_id: " ++ id ++ "\nagent: explore\nstatus: step limit\n\n" ++ no_final_text, try resultText(a, id, "explore", .step_limit, "", "", ""));
    try T.expectEqualStrings("task_id: " ++ id ++ "\nagent: explore\nstatus: failed\nerror: HTTP 500\n\n" ++ no_final_text, try resultText(a, id, "explore", .failed, "HTTP 500", "", " \n"));
    try T.expectEqualStrings("task_id: " ++ id ++ "\nagent: explore\nstatus: cancelled\n\npartial", try resultText(a, id, "explore", .cancelled, "", "", "partial"));
    // M3b R32: the worktree's lines come before the blank line.
    try T.expectEqualStrings("task_id: " ++ id ++ "\nagent: explore\nstatus: failed\nerror: x\nworktree: /p/.worktrees/w\n\n" ++ no_final_text, try resultText(a, id, "explore", .failed, "x", "worktree: /p/.worktrees/w\n", ""));
```

In `src/subagent/runner_test.zig`, replace:

```zig
const task_tool = @import("task_tool.zig");
const Runner = @import("runner.zig").Runner;
```

with:

```zig
const task_tool = @import("task_tool.zig");
const worktree_task = @import("worktree_task.zig");
const vcs = @import("../vcs/vcs.zig");
const Runner = @import("runner.zig").Runner;
```

and replace:

```zig
    try std.testing.expectEqualStrings(task_tool.worktree_text, got[1]);
```

with:

```zig
    // M3b R30: the rig's `.git` is an empty folder, which the safety check refuses.
    try std.testing.expectEqualStrings(vcs.unsafe_text, got[1]);
```

Add to the end of `src/subagent/runner_test.zig`:

```zig
inline fn treeCall(comptime description: []const u8, comptime prompt: []const u8, comptime name: []const u8) []const u8 {
    return "{\"name\":\"task\",\"args\":{\"description\":\"" ++ description ++ "\",\"prompt\":\"" ++ prompt ++ "\",\"agent\":\"" ++ name ++ "\",\"worktree\":true}}";
}

/// `/bin/sh -c line` in the rig's project; its output, in the history arena.
fn sh(r: *Rig, line: []const u8) ![]const u8 {
    const out = try shared.process.run(gpa, r.h.io, .{ .argv = &.{ "/bin/sh", "-c", line }, .cwd = r.h.root, .env = &r.h.env, .timeout_ms = 60_000, .max_output_bytes = 1 << 16 });
    defer gpa.free(out.output);
    if (out.exit_code != 0) {
        std.debug.print("{s}\n{s}\n", .{ line, out.output });
        return error.CommandFailed;
    }
    return r.h.history_arena.allocator().dupe(u8, out.output);
}

/// Makes the rig's project a git repository with one commit (M3b Global Constraints).
fn gitRepo(r: *Rig) !void {
    for ([_][2][]const u8{ .{ "PATH", "/usr/bin:/bin:/opt/homebrew/bin:/usr/local/bin" }, .{ "HOME", r.h.base }, .{ "GIT_CONFIG_GLOBAL", "/dev/null" }, .{ "GIT_CONFIG_NOSYSTEM", "1" } }) |v| try r.h.env.put(v[0], v[1]);
    try r.h.tmp.dir.deleteTree(r.h.io, "repo/.git");
    _ = try sh(r, "git -c init.defaultBranch=main init -q && echo one > a && git add a && " ++ vcs.testing.commit ++ " -m one");
}

test "M3b R32: a worktree that the child left empty goes, with its branch; the meta names it" {
    const r = try Rig.init("{\"tool_calls\":[" ++ treeCall("Look", "job-l", "small") ++ "]}\n" ++
        "{\"match\":\"job-l\",\"text\":\"nothing to change\"}\n" ++
        "{\"text\":\"all done\"}\n", 10);
    defer r.deinit();
    try gitRepo(r);
    const res = try agent.runTurn(try r.attach("build"), "go");
    try std.testing.expectEqual(agent.TurnResult.Status.done, res.status);
    const a = r.h.history_arena.allocator();
    const got = try r.results();
    const id = Rig.idOf(got[0]);
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(a, "task_id: {s}\nagent: small\nstatus: done\n\nnothing to change", .{id}), got[0]);
    const meta = (try r.h.store.childMeta(a, r.h.root, id)).?;
    try std.testing.expectEqualStrings("look", meta.worktree);
    try std.testing.expectEqualStrings(try std.fs.path.join(a, &.{ r.h.root, ".worktrees", "look" }), meta.worktree_path);
    try std.testing.expectError(error.FileNotFound, r.h.tmp.dir.access(r.h.io, "repo/.worktrees/look", .{}));
    try std.testing.expectEqualStrings("", try sh(r, "git branch --list cx/look"));
}

test "M3b R32: a worktree that the child wrote to stays, with the result lines; changes of the project are warned about" {
    const r = try Rig.init("{\"tool_calls\":[" ++ treeCall("Write it", "job-w", "small") ++ "]}\n" ++
        "{\"match\":\"job-w\",\"tool_calls\":[{\"name\":\"write\",\"args\":{\"path\":\"w.txt\",\"content\":\"x\"}}]}\n" ++
        "{\"match\":\"job-w\",\"text\":\"wrote\"}\n" ++
        "{\"text\":\"all done\"}\n", 10);
    defer r.deinit();
    try gitRepo(r);
    _ = try sh(r, "echo two > a");
    _ = try agent.runTurn(try r.attach("build"), "go");
    const a = r.h.history_arena.allocator();
    const got = try r.results();
    const id = Rig.idOf(got[0]);
    const path = try std.fs.path.join(a, &.{ r.h.root, ".worktrees", "write-it" });
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(a, "task_id: {s}\nagent: small\nstatus: done\n" ++
        "warning: the task started from the last commit; the uncommitted changes of {s} are not in its worktree\n" ++
        "worktree: {s}\nbranch: cx/write-it\ncommits: 0\nchanged files:\n  ?? w.txt\n\nwrote", .{ id, r.h.root, path }), got[0]);
    // The child's root was its worktree, made from the last commit.
    try r.h.tmp.dir.access(r.h.io, "repo/.worktrees/write-it/w.txt", .{});
    try std.testing.expectError(error.FileNotFound, r.h.tmp.dir.access(r.h.io, "repo/w.txt", .{}));
    try std.testing.expectEqualStrings("one\n", try r.h.tmp.dir.readFileAlloc(r.h.io, "repo/.worktrees/write-it/a", a, .limited(64)));
    try std.testing.expectEqualStrings("two\n", try r.h.tmp.dir.readFileAlloc(r.h.io, "repo/a", a, .limited(64)));
}

test "M3b R32, R34: a resumed task runs in its worktree; when that is gone, the call fails and the turn goes on" {
    const turn_one = "{\"tool_calls\":[" ++ treeCall("Again", "job-a one", "small") ++ "]}\n" ++
        "{\"match\":\"job-a one\",\"tool_calls\":[{\"name\":\"write\",\"args\":{\"path\":\"w.txt\",\"content\":\"x\"}}]}\n" ++
        "{\"match\":\"job-a one\",\"text\":\"first\"}\n" ++
        "{\"text\":\"turn one done\"}\n";
    const r = try Rig.init(turn_one, 10);
    defer r.deinit();
    try gitRepo(r);
    _ = try agent.runTurn(try r.attach("build"), "go");
    const a = r.h.history_arena.allocator();
    const id = try a.dupe(u8, Rig.idOf((try r.results())[0]));
    const path = try std.fs.path.join(a, &.{ r.h.root, ".worktrees", "again" });
    r.runner.deinit();
    // Turn two: the same task, without `worktree`, goes on in its worktree.
    const turn_two = try std.fmt.allocPrint(a, "{{\"tool_calls\":[{{\"name\":\"task\",\"args\":{{\"description\":\"Again\",\"prompt\":\"job-a two\",\"agent\":\"small\",\"task_id\":\"{s}\"}}}}]}}\n" ++
        "{{\"match\":\"job-a two\",\"tool_calls\":[{{\"name\":\"write\",\"args\":{{\"path\":\"v.txt\",\"content\":\"y\"}}}}]}}\n" ++
        "{{\"match\":\"job-a two\",\"text\":\"second\"}}\n" ++
        "{{\"text\":\"turn two done\"}}\n", .{id});
    try r.h.tmp.dir.writeFile(r.h.io, .{ .sub_path = "script.jsonl", .data = try std.mem.concat(a, u8, &.{ turn_one, turn_two }) });
    r.h.history.clearRetainingCapacity();
    _ = try agent.runTurn(try r.attach("build"), "go on");
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(a, "task_id: {s}\nagent: small\nstatus: done\n" ++
        "worktree: {s}\nbranch: cx/again\ncommits: 0\nchanged files:\n  ?? v.txt\n  ?? w.txt\n\nsecond", .{ id, path }), (try r.results())[0]);
    try r.h.tmp.dir.access(r.h.io, "repo/.worktrees/again/v.txt", .{});
    r.runner.deinit();
    // Turn three: the worktree was removed.
    _ = try sh(r, "git worktree remove --force .worktrees/again && git branch -D cx/again");
    const turn_three = try std.fmt.allocPrint(a, "{{\"tool_calls\":[{{\"name\":\"task\",\"args\":{{\"description\":\"Again\",\"prompt\":\"job-a three\",\"agent\":\"small\",\"task_id\":\"{s}\"}}}}]}}\n" ++
        "{{\"text\":\"turn three done\"}}\n", .{id});
    try r.h.tmp.dir.writeFile(r.h.io, .{ .sub_path = "script.jsonl", .data = try std.mem.concat(a, u8, &.{ turn_one, turn_two, turn_three }) });
    r.h.history.clearRetainingCapacity();
    const res = try agent.runTurn(try r.attach("build"), "and on");
    try std.testing.expectEqual(agent.TurnResult.Status.done, res.status);
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(a, "the worktree of task {s} was removed; start a new task", .{id}), (try r.results())[0]);
}

test "M3b R32: a removal that fails keeps the worktree and says why" {
    const r = try Rig.init("{\"tool_calls\":[" ++ treeCall("Lock", "job-k", "small") ++ "]}\n" ++
        "{\"match\":\"job-k\",\"tool_calls\":[{\"name\":\"shell\",\"args\":{\"command\":\"git worktree lock .\"}}]}\n" ++
        "{\"match\":\"job-k\",\"text\":\"locked\"}\n" ++
        "{\"text\":\"all done\"}\n", 10);
    defer r.deinit();
    try gitRepo(r);
    _ = try agent.runTurn(try r.attach("build"), "go");
    const a = r.h.history_arena.allocator();
    const path = try std.fs.path.join(a, &.{ r.h.root, ".worktrees", "lock" });
    const got = (try r.results())[0];
    errdefer std.debug.print("{s}\n", .{got});
    try std.testing.expect(has(got, try std.fmt.allocPrint(a, "\nworktree: {s} (not removed: git worktree failed: fatal: cannot remove a locked working tree", .{path})));
    try r.h.tmp.dir.access(r.h.io, "repo/.worktrees/lock", .{});
}

test "M3b R32, R34: worktree: true needs a git repository, and the turn goes on" {
    const r = try Rig.init("{\"tool_calls\":[" ++ treeCall("Tree", "job-t", "small") ++ "]}\n" ++
        "{\"text\":\"all done\"}\n", 10);
    defer r.deinit();
    try r.h.tmp.dir.deleteTree(r.h.io, "repo/.git");
    const res = try agent.runTurn(try r.attach("build"), "go");
    try std.testing.expectEqual(agent.TurnResult.Status.done, res.status);
    try std.testing.expectEqualStrings(worktree_task.needs_repo_text, (try r.results())[0]);
    // Refused before it had a session or a slot.
    try std.testing.expectEqual(@as(usize, 0), r.runner.slots.order_len);
}

test "M3b R28, R32: four worktree tasks of one step get their own names and all go when they end together" {
    const r = try Rig.init("{\"tool_calls\":[" ++ treeCall("Same", "job-s1", "small") ++ "," ++ treeCall("Same", "job-s2", "small") ++ "," ++
        treeCall("Same", "job-s3", "small") ++ "," ++ treeCall("Same", "job-s4", "small") ++ "]}\n" ++
        "{\"match\":\"job-s1\",\"text\":\"one\"}\n" ++
        "{\"match\":\"job-s2\",\"text\":\"two\"}\n" ++
        "{\"match\":\"job-s3\",\"text\":\"three\"}\n" ++
        "{\"match\":\"job-s4\",\"text\":\"four\"}\n" ++
        "{\"text\":\"all done\"}\n", 10);
    defer r.deinit();
    try gitRepo(r);
    _ = try agent.runTurn(try r.attach("build"), "go");
    const a = r.h.history_arena.allocator();
    const got = try r.results();
    try std.testing.expectEqual(@as(usize, 4), got.len);
    // A child that ends early frees its name, so a later call may reuse `same`
    // (R28 asks only that names be unique among worktrees that exist). The
    // test therefore checks shape and cleanup, not which call got which name.
    var seen: [4][]const u8 = undefined;
    for (got, 0..) |res, i| {
        errdefer std.debug.print("{s}\n", .{res});
        // Each was removed: no `worktree:` line, no `not removed`.
        try std.testing.expect(has(res, "\nstatus: done\n\n") and !has(res, "worktree:"));
        const meta = (try r.h.store.childMeta(a, r.h.root, Rig.idOf(res))).?;
        const n = meta.worktree;
        try std.testing.expect(std.mem.eql(u8, n, "same") or
            (std.mem.startsWith(u8, n, "same-") and n.len > "same-".len and
                std.mem.indexOfNone(u8, n["same-".len..], "0123456789") == null));
        seen[i] = n;
    }
    // While all four existed together their names were distinct: at least the
    // first call's name is `same`.
    try std.testing.expectEqualStrings("same", seen[0]);
    try std.testing.expectEqualStrings("", try sh(r, "git branch --list 'cx/*'"));
    try std.testing.expectEqualStrings("", try sh(r, "ls .worktrees"));
}
```

In `src/ui/task_cards.zig`, replace (in the test "M3b R24…"):

```zig
    const refused = try shown(a, try card(a, &store, "t9", .{ .name = "task", .arg = "", .status = .failed, .elapsed_ms = 0, .content = "worktrees are not supported yet" }, 80));
    try T.expect(std.mem.indexOf(u8, refused, "worktrees are not supported yet") != null);
```

with:

```zig
    const refused = try shown(a, try card(a, &store, "t9", .{ .name = "task", .arg = "", .status = .failed, .elapsed_ms = 0, .content = "worktree: true needs a git repository" }, 80));
    try T.expect(std.mem.indexOf(u8, refused, "worktree: true needs a git repository") != null);
```

- [ ] **Step 2: Run the tests to see them fail**

Run: `zig build test -Dtest-filter="M3b R32" --summary all`
Expected: FAIL to compile: `use of undeclared identifier 'Env'` (in `worktree_task.zig`) and `expected 6 argument(s), found 7` (`resultText`).

- [ ] **Step 3: Write the code**

In `src/subagent/worktree_task.zig`, replace:

```zig
//! M3b R32: the worktree of a `task` call.
const std = @import("std");
const vcs = @import("../vcs/vcs.zig");
```

with:

```zig
//! M3b R32: the worktree of a `task` call. `start` makes it before the child's session, on the
//! parent's task in call order, so no two calls race for a name. `reopen` finds a resumed task's.
//! `end` looks at it after the child and removes it when the child left nothing there. `drop`
//! removes the one of a call that never ran.
const std = @import("std");
const shared = @import("../shared/shared.zig");
const permissions = @import("../permissions/permissions.zig");
const tools = @import("../tools/tools.zig");
const vcs = @import("../vcs/vcs.zig");

pub const needs_repo_text = "worktree: true needs a git repository";
pub const cancelled_text = "the task was cancelled before it started";
/// R35: the most changed files in a result.
pub const max_files = 50;

/// A task's worktree. Its strings live as long as the runner.
pub const Tree = struct {
    name: []const u8,
    path: []const u8,
    /// The folder cx runs in had changes when the worktree was made (a new task only).
    dirty_source: bool = false,
    /// The child's project: the worktree.
    places: permissions.patterns.Places,
    /// Hidden from git's failure texts: the parent's and the child's provider secrets.
    secrets: []const []const u8,
};

pub const Started = union(enum) { tree: Tree, refused: []const u8 };

/// What git needs of the parent turn.
pub const Env = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    /// The parent's cancel: it stops making a worktree, never removing one (`end`, `drop`).
    cancel: *const std.atomic.Value(bool),
    /// The parent's project root: the folder cx runs in.
    root: []const u8,

    fn git(e: Env, secrets: []const []const u8, cancel: ?*const std.atomic.Value(bool)) vcs.Git {
        return .{ .gpa = e.gpa, .io = e.io, .env = e.env, .safe = tools.git_files.checkAt, .cancel = cancel, .secrets = secrets };
    }
};

/// R28, R29: a new worktree named after `description`. `ra` holds the tree, `a` a refusal's text.
pub fn start(e: Env, ra: std.mem.Allocator, a: std.mem.Allocator, description: []const u8, secrets: []const []const u8) error{OutOfMemory}!Started {
    var git = e.git(secrets, e.cancel);
    var w = vcs.Worktrees.open(a, &git, e.root) catch |err| return refusal(e, &git, err);
    const made = w.create(description) catch |err| return refusal(e, &git, err);
    const places = tools.targets.places(ra, e.io, e.env, made.path) catch |err| {
        // The new worktree goes again. A cancel that `std.Io` delivered, here or during the
        // removal, is put back once.
        const cancelled = if (w.remove(made.name, true)) |_| false else |x| x == error.Canceled;
        if (err == error.Canceled or cancelled) {
            e.io.recancel();
            return .{ .refused = cancelled_text };
        }
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return .{ .refused = try std.fmt.allocPrint(a, "the worktree {s} cannot be looked at: {t}", .{ made.path, err }) };
    };
    return .{ .tree = .{
        .name = try ra.dupe(u8, made.name),
        .path = try ra.dupe(u8, made.path),
        .dirty_source = made.dirty_source,
        .places = places,
        .secrets = secrets,
    } };
}

/// R32: a resumed task's recorded worktree, while its folder and branch are there.
pub fn reopen(e: Env, ra: std.mem.Allocator, a: std.mem.Allocator, id: []const u8, name: []const u8, path: []const u8, secrets: []const []const u8) error{OutOfMemory}!Started {
    const removed: Started = .{ .refused = try std.fmt.allocPrint(a, "the worktree of task {s} was removed; start a new task", .{id}) };
    var git = e.git(secrets, e.cancel);
    var w = vcs.Worktrees.open(a, &git, e.root) catch |err| return if (err == error.NotARepository) removed else refusal(e, &git, err);
    const l = (w.find(name) catch |err| return refusal(e, &git, err)) orelse return removed;
    if (l.state == .missing or !std.mem.eql(u8, l.path, path)) return removed;
    const places = tools.targets.places(ra, e.io, e.env, path) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        if (err == error.Canceled) {
            e.io.recancel();
            return .{ .refused = cancelled_text };
        }
        return .{ .refused = try std.fmt.allocPrint(a, "the worktree {s} cannot be looked at: {t}", .{ path, err }) };
    };
    return .{ .tree = .{ .name = try ra.dupe(u8, name), .path = try ra.dupe(u8, path), .places = places, .secrets = secrets } };
}

/// R32: the result's lines about the worktree, after the child. One without changes and new
/// commits is removed with its branch; otherwise it stays and the lines say what is in it. In `a`.
pub fn end(e: Env, a: std.mem.Allocator, t: Tree) error{ OutOfMemory, Canceled }![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    if (t.dirty_source) try out.print(a, "warning: the task started from the last commit; the uncommitted changes of {s} are not in its worktree\n", .{e.root});
    // Not stopped by the parent's cancel: a cancelled child's empty worktree goes too.
    var git = e.git(t.secrets, null);
    const kept = keep(a, &git, e.root, t.name) catch |err| switch (err) {
        error.OutOfMemory, error.Canceled => |x| return x,
        error.Failed, error.NotARepository => {
            try out.print(a, "worktree: {s} (not removed: {s})\n", .{ t.path, git.why });
            return out.items;
        },
    };
    const ch = kept orelse return out.items;
    try out.print(a, "worktree: {s}\nbranch: cx/{s}\ncommits: {d}\nchanged files:\n", .{ t.path, t.name, ch.commits });
    for (ch.files[0..@min(ch.files.len, max_files)]) |f| try out.print(a, "  {s}\n", .{try shared.sanitize.line(a, f)});
    if (ch.files.len > max_files) try out.print(a, "  … {d} more\n", .{ch.files.len - max_files});
    return out.items;
}

/// The worktree of a call that never ran: removed when nothing is in it. Best effort.
pub fn drop(e: Env, t: Tree) void {
    var arena = std.heap.ArenaAllocator.init(e.gpa);
    defer arena.deinit();
    var git = e.git(t.secrets, null);
    if (keep(arena.allocator(), &git, e.root, t.name)) |_| {} else |err| if (err == error.Canceled) e.io.recancel();
}

/// The worktree's changes when it stays; null when it was removed.
fn keep(a: std.mem.Allocator, git: *vcs.Git, root: []const u8, name: []const u8) vcs.Error!?vcs.Changes {
    var w = try vcs.Worktrees.open(a, git, root);
    const ch = try w.changes(name);
    if (ch.files.len > 0 or ch.commits > 0) return ch;
    try w.remove(name, false);
    return null;
}

/// R32, R34: the text of a call that cannot start.
fn refusal(e: Env, git: *const vcs.Git, err: vcs.Error) error{OutOfMemory}!Started {
    return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        error.NotARepository => .{ .refused = needs_repo_text },
        error.Failed => .{ .refused = git.why },
        // The parent's turn blocks such a cancel here; it stays pending.
        error.Canceled => c: {
            e.io.recancel();
            break :c .{ .refused = cancelled_text };
        },
    };
}
```

In `src/subagent/task_tool.zig`, delete the line:

```zig
pub const worktree_text = "worktrees are not supported yet";
```

and delete the line:

```zig
    if (args.worktree) return .{ .refused = worktree_text };
```

and delete the line (in the fuzz target `task_args`):

```zig
                    try std.testing.expect(!o.args.worktree);
```

and replace:

```zig
/// R16: what the parent's model gets. `err`: for `failed`, redacted already. `final`: the child's
/// last text; blank: `no_final_text`.
pub fn resultText(a: std.mem.Allocator, id: []const u8, agent: []const u8, status: Status, err: []const u8, final: []const u8) error{OutOfMemory}![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.print(a, "task_id: {s}\nagent: {s}\nstatus: {s}\n", .{ id, agent, status.text() });
    if (status == .failed) try out.print(a, "error: {s}\n", .{err});
```

with:

```zig
/// R16: what the parent's model gets. `err`: for `failed`, redacted already. `head`: more lines
/// before the blank one, each ending in `\n` (M3b R32: the worktree's). `final`: the child's last
/// text; blank: `no_final_text`.
pub fn resultText(a: std.mem.Allocator, id: []const u8, agent: []const u8, status: Status, err: []const u8, head: []const u8, final: []const u8) error{OutOfMemory}![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.print(a, "task_id: {s}\nagent: {s}\nstatus: {s}\n", .{ id, agent, status.text() });
    if (status == .failed) try out.print(a, "error: {s}\n", .{err});
    try out.appendSlice(a, head);
```

In `src/subagent/runner.zig`, replace:

```zig
const Running = @import("running.zig").Running;
```

with:

```zig
const Running = @import("running.zig").Running;
const worktree_task = @import("worktree_task.zig");
```

and replace:

```zig
    resumed: bool,
    taken: bool = false,
};
```

with:

```zig
    resumed: bool,
    /// M3b R32: the child's worktree, made or found by `prepare`.
    tree: ?worktree_task.Tree = null,
    taken: bool = false,
};
```

and replace (in the `Runner` struct):

```zig
    pending_len: usize = 0,
```

with:

```zig
    pending_len: usize = 0,
    /// M3b R30, R32: one worktree command of this runner at a time. A removal deletes folders
    /// under `.git` that another command's safety check would be walking.
    tree_mutex: std.Io.Mutex = .init,
```

and replace (in `deinit`):

```zig
        for (r.pending[0..r.pending_len]) |p| if (!p.taken) {
            r.slots.forget(r.io, p.ticket);
            p.sess.close();
        };
```

with:

```zig
        for (r.pending[0..r.pending_len]) |p| if (!p.taken) {
            r.slots.forget(r.io, p.ticket);
            p.sess.close();
            if (p.tree) |t| r.dropTree(t);
        };
```

and replace (in `finished`):

```zig
        // The child session stays, empty: nothing names it.
        p.sess.close();
    }
```

with:

```zig
        // The child session stays, empty: nothing names it.
        p.sess.close();
        if (p.tree) |t| r.dropTree(t);
    }

    /// `worktree_task.drop` under `tree_mutex`.
    fn dropTree(r: *Runner, t: worktree_task.Tree) void {
        r.tree_mutex.lockUncancelable(r.io);
        defer r.tree_mutex.unlock(r.io);
        worktree_task.drop(r.treeEnv(), t);
    }

    fn treeEnv(r: *Runner) worktree_task.Env {
        const pt = r.parent;
        return .{ .gpa = r.gpa, .io = r.io, .env = pt.env, .cancel = pt.cancel, .root = pt.root };
    }

    /// R30: the provider secrets that git's failure texts hide, of the parent's and the child's
    /// models; in the runner's arena. Null after a cancel of the task, which stays pending.
    fn secretsFor(r: *Runner, model: []const u8) error{OutOfMemory}!?[]const []const u8 {
        const known = gateway.secrets.known(r.parent.gw, r.arena.allocator(), &.{ r.parent.model_ref, model }) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Canceled => {
                r.io.recancel();
                return null;
            },
        };
        return known;
    }
```

and replace (in `prepare`):

```zig
        var resumed = false;
```

with:

```zig
        var resumed = false;
        var tree: ?worktree_task.Tree = null;
```

and replace (in `prepare`):

```zig
            if (full) {
                opened.close();
                return task_tool.too_many_text;
            }
            break :s opened;
        } else if (full) return task_tool.too_many_text else r.opts.store.createChild(pt.root, model, pt.session.id, ok.child.name, title(ok.args.description)) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return try std.fmt.allocPrint(a, "the task's session cannot be created: {s}", .{@errorName(e)}),
        };
```

with:

```zig
            if (full) {
                opened.close();
                return task_tool.too_many_text;
            }
            // R32: a resumed task runs in its recorded worktree, whatever `worktree` says.
            const m = meta.?;
            if (m.worktree_path.len > 0) {
                const secrets = try r.secretsFor(model) orelse {
                    opened.close();
                    return worktree_task.cancelled_text;
                };
                r.tree_mutex.lockUncancelable(r.io);
                const got = worktree_task.reopen(r.treeEnv(), ra, a, id, m.worktree, m.worktree_path, secrets);
                r.tree_mutex.unlock(r.io);
                switch (try got) {
                    .refused => |why| {
                        opened.close();
                        return why;
                    },
                    .tree => |t| tree = t,
                }
            }
            break :s opened;
        } else n: {
            if (full) return task_tool.too_many_text;
            // R32: the worktree first, so that a failure refuses the call before it has a session.
            if (ok.args.worktree) {
                const secrets = try r.secretsFor(model) orelse return worktree_task.cancelled_text;
                r.tree_mutex.lockUncancelable(r.io);
                const got = worktree_task.start(r.treeEnv(), ra, a, ok.args.description, secrets);
                r.tree_mutex.unlock(r.io);
                switch (try got) {
                    .refused => |why| return why,
                    .tree => |t| tree = t,
                }
            }
            break :n r.opts.store.createChildIn(pt.root, model, .{
                .parent = pt.session.id,
                .agent = ok.child.name,
                .title = title(ok.args.description),
                .worktree = if (tree) |t| t.name else "",
                .worktree_path = if (tree) |t| t.path else "",
            }) catch |e| {
                if (tree) |t| r.dropTree(t);
                return switch (e) {
                    error.OutOfMemory => error.OutOfMemory,
                    else => try std.fmt.allocPrint(a, "the task's session cannot be created: {s}", .{@errorName(e)}),
                };
            };
        };
```

and replace (in `prepare`; A3: a new worktree goes again when the rest of `prepare` runs out of memory):

```zig
        errdefer sess.close();
```

with:

```zig
        errdefer sess.close();
        errdefer if (!resumed) if (tree) |t| r.dropTree(t);
```

and replace (in `prepare`):

```zig
            .resumed = resumed,
        };
```

with:

```zig
            .resumed = resumed,
            .tree = tree,
        };
```

and replace (in `runChild`):

```zig
            .root = pt.root,
            .cwd = pt.cwd,
```

with:

```zig
            // R32: a worktree is the child's project.
            .root = if (p.tree) |t| t.path else pt.root,
            .cwd = if (p.tree) |t| t.path else pt.cwd,
```

and replace (in `runChild`):

```zig
        child.agent_rules = &rules;
```

with:

```zig
        child.agent_rules = &rules;
        child.places = if (p.tree) |t| t.places else null;
```

and replace (in `result`):

```zig
        const text = try task_tool.resultText(a, p.sess.id, p.child.name, status, clean, final);
```

with:

```zig
        // R32: the worktree after the child, whatever its end.
        // A1: one worktree command at a time in this runner (see `tree_mutex`).
        if (p.tree != null) r.tree_mutex.lockUncancelable(r.io);
        defer if (p.tree != null) r.tree_mutex.unlock(r.io);
        const head: []const u8 = if (p.tree) |t| worktree_task.end(r.treeEnv(), a, t) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Canceled => c: {
                tctx.task_canceled = true;
                break :c try std.fmt.allocPrint(a, "worktree: {s} (not removed: the task was cancelled)\n", .{t.path});
            },
        } else "";
        const text = try task_tool.resultText(a, p.sess.id, p.child.name, status, clean, head, final);
```

- [ ] **Step 4: Run the tests**

Run: `zig build test -Dtest-filter="M3b R32" --summary all && zig build test -Dtest-filter="M3b R28, R32" --summary all && zig build test -Dtest-filter="M3b R15" --summary all && zig build test -Dtest-filter="M3b R16" --summary all && zig build test -Dtest-filter="M3b R24" --summary all`
Expected: PASS.

Run: `zig build fuzz -Dfuzz-target=task_args --summary all`
Expected: PASS.

Run: `bash scripts/check-boundaries.sh && wc -l src/subagent/runner.zig src/subagent/runner_test.zig src/subagent/worktree_task.zig src/subagent/task_tool.zig src/ui/task_cards.zig`
Expected: exit 0; each under 1,450 (about 425, 640, 200, 342 and 244).

- [ ] **Step 5: Run the whole check**

Run: `task fmt && task ci`
Expected: exit 0.

- [ ] **Step 6: Commit**

```bash
git add src/subagent/worktree_task.zig src/subagent/runner.zig src/subagent/task_tool.zig src/subagent/subagent.zig src/subagent/runner_test.zig src/ui/task_cards.zig
git commit -m "feat(subagent): worktree: true runs a task in a worktree of its own, removed when the child left it empty

Claude-Session: https://claude.ai/code/session_013kg9L3isTJdk8x68gw6yuv"
```

---

### Task 9: Phase 3 end to end, and the docs

**Implements:** R32 (e2e), R37 (phase 3)

**Files:**
- Modify: `tests/e2e/worktrees.zig`: two `worktree: true` tests
- Modify: `docs/agents.md`: the `worktree` row of the task table, the result block, new sections "Worktrees" and "`cx worktree`", "Limits", "What to keep in mind"
- Modify: `docs/permissions.md`: "Children of a task"
- Modify: `README.md`: the agents paragraph
- Modify: `docs/orchestration/specs/2026-12-11-cx-architecture-design.md`: R38 and the §11 M3 row
- Test: `tests/e2e/worktrees.zig`

**Interfaces:**
- Consumes: `gitRepo` (Task 6); the harness's `Project.init(script)`, `.run`, `.runRaw`, `.fakeLog`, `.fileExists`; the result lines of Task 8.
- Produces: nothing new in code.

**Know this first:**
- `cx ask` prints the parent's final text. The child's result reaches the parent's model as a tool result. The fake provider writes each request, history included, to `fake.log`, so the parent's second request holds the result lines.
- `cx ask` without `--yes` denies the child's `write` (nobody to ask, exit 2). The write test passes `--yes`.

- [ ] **Step 1: Write the failing tests**

Add to the end of `tests/e2e/worktrees.zig`:

```zig
inline fn treeTask(comptime description: []const u8, comptime prompt: []const u8) []const u8 {
    return "{\"name\":\"task\",\"args\":{\"description\":\"" ++ description ++ "\",\"prompt\":\"" ++ prompt ++ "\",\"agent\":\"general\",\"worktree\":true}}";
}

test "M3b R32: a worktree task that changed nothing leaves no worktree and no branch" {
    const p = try H.Project.init("{\"tool_calls\":[" ++ treeTask("Look", "job-l") ++ "]}\n" ++
        "{\"match\":\"job-l\",\"text\":\"nothing to do\"}\n" ++
        "{\"text\":\"parent done\"}\n");
    defer p.deinit();
    try gitRepo(p);
    const r = try p.run(&.{ "ask", "go" }, null);
    try std.testing.expectEqual(@as(u8, 0), r.code);
    try expect(contains(r.stdout, "parent done"));
    try expect(contains(try p.fakeLog(), "status: done"));
    try expect(!try p.fileExists(".worktrees/look"));
    try std.testing.expectEqualStrings("", (try p.runRaw(&.{ "git", "branch", "--list", "cx/look" })).stdout);
    try std.testing.expectEqualStrings("no cx worktrees\n", (try p.run(&.{ "worktree", "list" }, null)).stdout);
}

test "M3b R32: a worktree task that wrote a file keeps its worktree and says what is in it" {
    const p = try H.Project.init("{\"tool_calls\":[" ++ treeTask("Write", "job-w") ++ "]}\n" ++
        "{\"match\":\"job-w\",\"tool_calls\":[{\"name\":\"write\",\"args\":{\"path\":\"w.txt\",\"content\":\"x\"}}]}\n" ++
        "{\"match\":\"job-w\",\"text\":\"wrote it\"}\n" ++
        "{\"text\":\"parent done\"}\n");
    defer p.deinit();
    try gitRepo(p);
    const r = try p.run(&.{ "ask", "--yes", "go" }, null);
    try std.testing.expectEqual(@as(u8, 0), r.code);
    const log = try p.fakeLog();
    try expect(contains(log, "branch: cx/write"));
    try expect(contains(log, "?? w.txt"));
    try expect(try p.fileExists(".worktrees/write/w.txt"));
    try expect(!try p.fileExists("w.txt"));
    const listed = try p.run(&.{ "worktree", "list" }, null);
    try expect(contains(listed.stdout, "write  cx/write  ") and contains(listed.stdout, "  changes\n"));
}
```

- [ ] **Step 2: Run the tests**

Run: `zig build && task test:e2e`
Expected: PASS (Task 8 made these work; they check the built binary end to end). If either fails, the binary misses part of Task 8: fix that before going on.

- [ ] **Step 3: Write the docs**

In `docs/agents.md`, replace:

```markdown
| `worktree` | `true` is refused for now: `worktrees are not supported yet` |
```

with:

```markdown
| `worktree` | optional: `true` runs the child in a git worktree of its own (see [Worktrees](#worktrees)) |
```

and replace:

~~~markdown
error: <reason>          (only when failed)

<the child's last message>
~~~

with:

~~~markdown
error: <reason>          (only when failed)
worktree: <path>         (only for a worktree that stays; see Worktrees)

<the child's last message>
~~~

and replace:

```markdown
### Limits

4 children at once, 32 tasks per turn, a 64 KiB prompt, a 100-byte description, 20 earlier ids listed in a `task_id` error, and 20 child lines per card in the UI.
```

with:

~~~markdown
### Worktrees

With `worktree: true`, cx makes a git worktree for the task before it starts: the folder `.worktrees/<name>` in the repository's main folder, on a new branch `cx/<name>` from the last commit of the folder cx runs in. The name comes from the description: lower case, `a-z`, `0-9` and `-`, at most 40 characters, `task` when nothing is left. When the folder or the branch is taken, cx tries `<name>-2` up to `<name>-50`. cx adds `/.worktrees/` to `.git/info/exclude` (never to `.gitignore`), and leaves anything else in `.worktrees` alone.

The child works in the worktree: it is the child's project folder for its tools, its prompt, its hooks and its permissions. A file of your main folder is outside that project for the child, so reading or changing it asks as for any folder outside the project.

When the child ends, cx looks at the worktree. When the child changed no file and made no commit, cx removes the worktree and its branch. Otherwise the worktree stays, and the result says what is in it:

```
worktree: /path/to/repo/.worktrees/fix-auth
branch: cx/fix-auth
commits: 1
changed files:
  M src/auth.zig
  ?? src/auth_test.zig
```

At most 50 files are listed, then `… N more`. When your folder had changes that were not committed, the result starts with a warning: the task began from the last commit, without them. When cx cannot remove an empty worktree, the result says `worktree: <path> (not removed: <why>)`.

A `task_id` call goes on in the task's worktree, with or without `worktree`. When that worktree was removed, the call fails: `the worktree of task <id> was removed; start a new task`.

Before every git command cx runs the same check as auto mode's for git: a repository whose config could start a program (hooks, filters, `core.sshCommand`, `core.fsmonitor` and other keys) or that cx cannot read is refused with that check's message. Git runs with hooks off, without prompts, without fetching, with a `PATH` that leaves out the project, and with at most 30 s and 1 MiB of output per command. `worktree: true` outside a git repository fails with `worktree: true needs a git repository`; in a repository without a commit, with `the repository has no commit yet; a worktree needs one`.

### Limits

4 children at once, 32 tasks per turn, a 64 KiB prompt, a 100-byte description, 20 earlier ids listed in a `task_id` error, 20 child lines per card in the UI, 50 changed files in a result, worktree names of 40 characters and 50 tries, and 30 s and 1 MiB of output per git command.
~~~

and replace:

```markdown
- The model writes each child's prompt. A child knows only that prompt, not your conversation.
```

with:

```markdown
- The model writes each child's prompt. A child knows only that prompt, not your conversation.
- Your own global git config (for example a Git LFS filter) still runs in worktree commands, as in your own shell. The safety check refuses many real repositories, for config keys it does not know; worktrees are then unavailable there, with its message.
- An approval you give a worktree child for "every edit in the project" also counts for the parent, in your main folder.
- Kept worktrees take disk space until you run `cx worktree remove`.
```

and replace:

```markdown
## The title agent
```

with:

~~~markdown
## `cx worktree`

```
cx worktree list
cx worktree create [name]
cx worktree remove <name> [--force]
```

`list` shows cx's worktrees of the repository you are in (also from inside one of them): its name, branch, folder and state, `changes`, `clean` or `missing` (the folder is gone). Worktrees that cx did not make, and any other folder in `.worktrees`, are not listed. `create` makes one as a task would (`task` when no name is given) and prints its folder. `remove` removes a worktree and its branch; with changed files or new commits it refuses unless you pass `--force`. Outside a git repository each prints `cx: not in a git repository`. Kept worktrees stay until you remove them.

## The title agent
~~~

In `docs/permissions.md`, replace:

```markdown
In `cx ask`, its question denies the call and `cx ask` exits 2, unless `--yes`. See [Agents](agents.md#tasks).
```

with:

```markdown
In `cx ask`, its question denies the call and `cx ask` exits 2, unless `--yes`. A child with `worktree: true` has its worktree as its project: patterns and "inside the project" count from the worktree, and your main folder is outside it. See [Agents](agents.md#tasks).
```

In `README.md`, replace:

```markdown
up to 4 at once, each in a session of its own and never with more permissions than its parent: [docs/agents.md](docs/agents.md).
```

with:

```markdown
up to 4 at once, each in a session of its own and never with more permissions than its parent, and with `worktree: true` in a git worktree of its own. `cx worktree list`, `create` and `remove` manage those worktrees: [docs/agents.md](docs/agents.md).
```

In `docs/orchestration/specs/2026-12-11-cx-architecture-design.md`, replace:

```markdown
- R38. `cx worktree list|create|remove` manages git worktrees on branches `cx/<name>`.
```

with:

```markdown
- R38. `cx worktree list|create|remove` manages git worktrees on branches `cx/<name>`. Details: `2026-12-16-cx-m3b-agents-design.md`.
```

and replace:

```markdown
phase 2, the `task` tool and its children without worktrees, done); M3c: ACP
```

with:

```markdown
phase 2, the `task` tool and its children without worktrees, done; phase 3, worktrees and `cx worktree`, done); M3c: ACP
```

- [ ] **Step 4: Check the docs**

Run: `grep -rn "worktrees are not supported yet" docs/*.md README.md src/`
Expected: no output.

Run: `grep -c "Details: \`2026-12-16-cx-m3b-agents-design.md\`" docs/orchestration/specs/2026-12-11-cx-architecture-design.md`
Expected: `3`.

Run: `wc -l docs/agents.md tests/e2e/worktrees.zig`
Expected: about 200 and 135.

- [ ] **Step 5: Run the whole check**

Run: `task fmt && task ci`
Expected: exit 0.

- [ ] **Step 6: Commit**

```bash
git add tests/e2e/worktrees.zig docs/agents.md docs/permissions.md README.md docs/orchestration/specs/2026-12-11-cx-architecture-design.md
git commit -m "test(e2e): worktree tasks end to end; docs: worktrees and cx worktree

Claude-Session: https://claude.ai/code/session_013kg9L3isTJdk8x68gw6yuv"
```
