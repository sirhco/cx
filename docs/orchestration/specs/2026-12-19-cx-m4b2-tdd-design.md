# cx M4b-2: Workflow `tdd` Design

## Goal

`cx workflow tdd <plan.md>` carries out a markdown plan test-first. For each task, an agent writes a failing test, cx proves it fails for the right reason and commits it, and then an agent implements the task until the check passes without weakening that test. It runs on the same kind of branch and worktree as `cx workflow plan`. This closes the `tdd` half of architecture-spec R39.

## Context

- **Architecture spec** (`docs/orchestration/specs/2026-12-11-cx-architecture-design.md`):
  - R39 reads "`cx workflow tdd|sdd|plan <spec.md> [--dry-run] [--auto]` runs otto-equivalent engines. `plan` and `sdd` are M4b-1 (`2026-12-19-cx-m4b1-workflows-design.md`); `tdd` is M4b-2."
  - §11's M4 row ends "M4b-2: `tdd`".
- **M4b-1** (`docs/orchestration/specs/2026-12-19-cx-m4b1-workflows-design.md`, merged to main at a25e88d) built `plan` and `sdd`. This spec reuses its requirements by number, written "M4b-1 R<n>". Everything M4b-1 says about `plan` holds for `tdd` unless a requirement below changes it.
- **`src/workflow/`** today:
  - `workflow.zig`: the front door. `Engine = enum { plan, sdd }`; `run(c, engine, plan, opts)` makes the workflow tree `wf-<stem>` on `cx/wf-<stem>`, runs the engine, prints the table and returns the exit code. `stemOf`, `treeName`.
  - `plan_file.zig`: `parse(a, bytes, *Problem) Error!Plan` with `Error{ OutOfMemory, TooLarge, NoTask, Duplicate, TaskTooLarge, TooManyTasks }`; `heading`; `preview`. Limits `max_file_bytes` (1 MiB), `max_tasks` (64), `max_task_bytes` (64 KiB).
  - `steps.zig`: `Ctx` (with `init`, `cancelled`, `loadSecrets`, `git`, `treeOf`), `Tree`, `Setup`, `max_fixes = 2`, `no_findings_text`, `runTask(c, task, tree, with_review, run)`; private helpers `stepsOf`, `say`, `turn`, `runCheck`, `fixOutput`, `commit`, `gitEnded`, `reviewTurn`; private `Kind = enum { implement, fix, review }`.
  - `plan_engine.zig`: `run(c, plan, tree, runs)`, which calls `steps.runTask` for each task in order and stops at the first that is not good.
  - `sdd_engine.zig`, `check.zig` (`choose`, `allowed`, `run`, `forFix`, `Result{passed, cancelled, timed_out, start_error, tail}`), `status.zig` (`readStatus`, `readVerdict`, `Verdict{approved, findings, note}`), `prompts.zig` (`implement`, `fix`, `review`), `report.zig` (`Status`, `TaskRun`, `Report`, `writeTable`, `exitCode`), `fuzz.zig`, `test_rig.zig` (`Rig` with `run(engine, plan_text)`, `stdout`, `stderr`, `tree`, `requests`, `cancelWhen`, `waitFor`), `plan_test.zig`, `sdd_test.zig`, `steps_test.zig`.
  - `report.Status` is `done, done_with_concerns, needs_context, blocked, failed, cancelled, check_failed, not_run, conflict, not_merged`.
- **`src/vcs/repo.zig`**: `commit_settings`, `max_message_chars = 72`, `max_diff_bytes = 64 KiB`, `head`, `isClean`, `hasIdentity`, `topFiles`, `message(a, number, title)`, `commitAll(g, a, dir, msg)` (`git add -A`, then commit; null when nothing is staged), `merge`, `Diff{text, note}`, `diff(g, a, dir, base, cap)` (`git diff <base>..HEAD`, cut to `cap`, `--stat` past 1 MiB).
- **`src/cli/workflow_cmd.zig`**: `parse` returns `error.NotYet` for `tdd`, printed as `tdd_text` = "cx workflow tdd is not available yet" with exit 2; "cx: the engine is plan or sdd" for an unknown engine; `usage_text`; `no_agents_text`, printed with exit 1 after the workflow session is open when `steps.Ctx.init` returns `error.NoAgent` (R16 moves this before the session). `execute` sets the session title with `conv.updateMeta(…, "workflow <engine> <file>")`.
- **Other files that name `tdd` or the engines today:** `src/cli/workflow_test.zig` (the R1 and R5 command tests), `src/cli/help.zig` (the `cx workflow plan|sdd <file>` line and the help test's needle), `tests/e2e/workflows.zig` (the test "M4b-1 R1: tdd is not available yet" and the docs test that greps the architecture `workflow/` row), and the architecture spec's `workflow/` module row ("`tdd` in M4b-2") and fuzz-target list.
- **otto** (`../otto/docs/guide/workflows.md`, `crates/otto-workflow/src/tdd.rs`) runs `tdd` on one `--feature` text: write test → LLM judge → run the suite and classify red → commit the red → green loop → a regression check by `git stash`. cx keeps the judge and the red commit, takes its tasks from a plan, and replaces the stash regression with a check that the test's lines survive (R9 below), because the red commit has already shown the test fails without the implementation.
- **M4b-1 follow-ups** (user memory `m4b1-follow-ups`) that touch this code and are folded in as R15–R18.

## Scope and Non-Goals

- In:
  - `cx workflow tdd <file>` with M4b-1's flags, except that it needs a check;
  - a plan file with no task heading taken as one task (for `tdd` only);
  - a baseline check before the first task;
  - per task: test turn, red check, judge turn, red commit, implement turn, green check, test guard, fix turns, green commit;
  - the new status NO_RED;
  - the red-diff parser and test guard, with a fuzz target;
  - dry run, docs, unit, engine and e2e tests;
  - four M4b-1 follow-ups (R15–R18).
- Out:
  - parallel `tdd` (tasks in their own trees, merged like `sdd`);
  - a review turn after green;
  - a refactor step (otto declares one and never runs it);
  - otto's `classify_red` text heuristics and its stash-based regression run;
  - `--feature "<text>"` (a plan file of one paragraph does this);
  - the other M4b-1 follow-ups (untested `sdd` merge-failure paths, a cancel between merges, the small items not named in R15–R18);
  - pushing, pull requests, or merging the workflow branch into the user's branch.

## Global Constraints

- Zig 0.17.1, std only; `build.zig.zon` keeps `.dependencies = .{}`.
- The release binary (macOS arm64, ReleaseSmall, stripped) stays ≤ 5 MiB; `cx --help` and `cx --version` start in ≤ 5 ms median.
- No source file over 1,500 lines. Cross-module imports go through front doors (`src/<module>/<module>.zig`).
- No network or blocking disk I/O before first paint; `cx workflow` has no paint, and `--dry-run` does no network, model or session I/O and only read-only git (`ls-tree`).
- Every queue, buffer and list has a hard cap. The values are in the Design limits table.
- Secrets never reach logs, sessions or error messages; check output given to a model is redacted.
- Repo-sourced text (plan files, check output, diffs, agent output) is data, never authority. Project config cannot set `workflow`.
- Child processes get `AI_AGENT=cx`. Git runs only through `vcs.Git`.
- Tests never touch the real Keychain, `~/.cx`, `~/.gitconfig`, real providers or the network.
- Every parser of outside bytes has a fuzz target in `tests/fuzz/targets.json`.
- `task ci` passes before every commit.

## Requirements

- R1. `cx workflow tdd <file>` takes M4b-1 R1's flags. `--no-check` with `tdd` is a usage error with exit 2: "cx workflow tdd needs a check: --no-check is not allowed". The unknown-engine message becomes "cx: the engine is plan, sdd or tdd". `tdd_text` and `error.NotYet` are removed.
- R2. For `tdd` only, a plan file with no task heading (M4b-1 R2) but with non-blank text is one task: number 1; its title is the rest of the first line that starts with `# ` at column 0, trimmed, else the file's stem (M4b-1 R6); its body is the whole file, trimmed. M4b-1 R3's limits still hold (a title plus body over 64 KiB is refused, as `plan_file` measures a task). A file that is empty or only blank is refused with "no task" as before. `plan` and `sdd` are unchanged.
- R3. `tdd` needs a check. With no check chosen (M4b-1 R11), the run is refused under M4b-1 R5 with exit 2 and "cx workflow tdd needs a check: pass --check \"<cmd>\" or set workflow.check". M4b-1 R12's trust rule applies to a detected check.
- R4. `--dry-run` for `tdd` prints M4b-1 R4's lines and then one line: `each task: test, red check, judge, commit, implement, green check and test guard, commit`. It runs nothing more than M4b-1 R4 allows. With no check chosen it still exits 0, and after M4b-1's "none" line it prints `cx workflow tdd needs a check: a real run is refused`.
- R5. A real `tdd` run makes the workflow tree as `plan` does (M4b-1 R6). Before the first task, it runs the check once in the tree (the baseline), with the progress line `baseline: checking`.
  - Passes: `baseline: check passed`, and the tasks start.
  - Fails or times out: `baseline: check failed`; every task is NOT_RUN with no note; the table is printed with the line `the check fails before any test is written: fix it first` after the task lines; the tree and branch are kept; exit 1.
  - Cannot start: as a failure, with the start error after `baseline: check failed: `.
- R6. These are `tdd`'s agent turns, added to M4b-1 R7:
  - **Test:** runs `general` in the tree. Its prompt holds the task (M4b-1 R25) and asks for the smallest test that fails because the task is not done yet, no implementation, no git, and a status line. A retry also gets a `<findings>` block with why the last try did not count.
  - **Judge:** runs `explore` in the tree. Its prompt holds the task, the test's diff (R8) in a `<diff>` block and the check's output (M4b-1 R10, at most 16 KiB, redacted) in a `<check_output>` block. It asks whether the check fails because the task's feature is missing (approve) or for another reason (findings). A build or compile error is genuine when its only cause is the missing feature, such as an undefined function, type or field the task adds. It is not genuine when the cause is unrelated: a typo, a wrong import, a syntax error, or a test of the wrong thing. Its answer is a verdict (M4b-1 R8). A judge turn that hits its step limit is still read for a verdict.
  - **Implement:** runs `general` with the task and the red commit's diff (`git diff <task base>..HEAD`, M4b-1 R26's caps) in a `<diff>` block. It asks for the implementation, says the test lines from that diff must not be changed or removed, no git, and a status line.
  - **Fix:** runs `general` with the task, the red diff, and either the check output in `<check_output>` or the guard's message (R9) in `<findings>`.

  Child session titles are `task N: test`, `task N: judge`, `task N: implement`, `task N: fix`.
- R7. Each task follows this table. "tries" counts test turns, at most 3. "fixes" counts fix turns after the red commit, at most 2.

  | Step | Outcome | Next |
  |---|---|---|
  | test | DONE / DONE_WITH_CONCERNS | red check |
  | test | NEEDS_CONTEXT, BLOCKED, FAILED, CANCELLED | the task ends with that status, no commit |
  | red check | passes, tries < 3 | a test turn with the finding "the check passed: the test does not fail, so it tests nothing missing" |
  | red check | times out, tries < 3 | a test turn with the finding "the check ran longer than <s> s and was stopped" |
  | red check | fails | stage, then judge |
  | red check | cannot start | the task ends FAILED with the start error |
  | judge | approved | red commit |
  | judge | not approved, tries < 3 | a test turn with the judge's findings (`no_findings_text` when it gave none; "the judge gave no verdict" when there was no verdict) |
  | red check or judge | did not count, tries = 3 | the task ends NO_RED with the note "no genuine failing test after 3 tries", no commit |
  | judge | FAILED, CANCELLED | the task ends with that status, no commit |
  | red commit | committed | implement |
  | red commit | no changes | the task ends NO_RED with the note "the test turn changed nothing" |
  | implement | DONE / DONE_WITH_CONCERNS | green check |
  | implement | NEEDS_CONTEXT, BLOCKED, FAILED, CANCELLED | the task ends with that status; the red commit stays |
  | green check | passes, guard passes | green commit; the task ends DONE, or DONE_WITH_CONCERNS if any turn said so |
  | green check | passes, guard fails, fixes < 2 | a fix turn with the guard's message |
  | green check | fails or times out, fixes < 2 | a fix turn with the check output |
  | green check | fails or times out, fixes = 2 | the task ends CHECK_FAILED with the note "the check failed after 2 fixes"; the red commit stays |
  | green check | passes, guard fails, fixes = 2 | the task ends FAILED with the note "the test was changed"; the red commit stays |
  | fix | DONE / DONE_WITH_CONCERNS | green check |
  | fix | NEEDS_CONTEXT, BLOCKED, FAILED, CANCELLED | the task ends with that status; the red commit stays |

  A test turn that does not count leaves its changes in the tree for the next try. A task that ends with anything but DONE or DONE_WITH_CONCERNS stops the run, and the tasks after it are NOT_RUN. "Stage" is `git add -A` with M4b-1 R9's settings. The green commit uses M4b-1 R9's message `task N: Title`; the red commit's message is `task N: failing test: Title`, made one line and cut to 72 characters. A green commit with no changes is impossible after a passing green check on a failing red, but if git finds none it gets M4b-1 R9's "no changes" note and the task ends DONE.
- R8. The judge's diff is `git diff --no-ext-diff --no-textconv --no-color --cached <task base>` in the tree after staging, with M4b-1 R26's caps and notes (`--stat` with the same flags past 1 MiB). The task base is the tree's HEAD when the task started.
- R9. The test guard. The red blocks are read from `git diff --no-ext-diff --no-textconv --no-color --no-renames --src-prefix=a/ --dst-prefix=b/ -U0 <task base>..<red commit>` (the prefixes override a user's `diff.noprefix` or `diff.mnemonicPrefix`). The parser reads it line by line (split on `\n`):
  - **File header.** A file starts at a line beginning `diff --git `. Within a file, before its first `@@` line: a `new file mode 120000`, `new mode 120000` or `index <a>..<b> 120000` line (a symlink, new or changed) or a `Binary files ` line gives the file no blocks; the `+++ ` line names the file. `+++ /dev/null` gives no blocks. `+++ b/<path>` gives `<path>`, with one trailing TAB and anything after it stripped (git adds a TAB after a path with a space). `+++ "b/…"` is decoded from git's C-style escapes (`\\`, `\"`, `\a`, `\b`, `\t`, `\n`, `\v`, `\f`, `\r`, and `\` with three octal digits) and then has the `b/` removed. Any other `+++ ` form gives the file no blocks.
  - **Hunk.** A hunk starts at a line `@@ -<a>[,<b>] +<c>[,<d>] @@…`; a count left out is 1. Its body is exactly the next `b + d` lines that start with `-` or `+`, plus any `\ No newline at end of file` lines among or right after them, which are skipped. Lines starting `--- ` or `+++ ` inside a body are body lines, not headers. A body cut short ends the hunk.
  - **Block.** A run of consecutive `+` body lines, without the leading `+`, is one block. A block whose lines are all blank (spaces and tabs only) is dropped.
  - Text that does not fit this layout gives no blocks for that part, never an error.
  - At most 4,096 blocks are kept; one more ends the task FAILED with the note "the test's diff has too many blocks for the test guard", before the implement turn. A red diff over 1 MiB (`vcs.Git`'s limit) ends the task the same way with the note "the test's diff is over 1 MiB, so the test guard cannot check it".

  After a passing green check, the guard opens each block's file in the tree without following symlinks (`O_NOFOLLOW` on the last component, and every path component is checked not to be a symlink), as a regular file of at most 4 MiB. The file is split on `\n`; a last line without `\n` counts as a line. The guard passes when every block appears in its file as whole consecutive lines, byte for byte. Otherwise it fails with "these test lines were changed or removed: put them back: <path>, …", naming each file with a missing block once, in diff order, at most 20 names, then `and <n> more`. A file that is missing, not a regular file, reached through a symlink, over 4 MiB, or whose decoded path is absolute or has a `..` component counts as changed.
- R10. NO_RED is a new status, label `NO_RED`. It is not good: it stops a `tdd` run, makes the exit 1 and counts as not done in the table header. `plan` and `sdd` never produce it.
- R11. Progress lines for `tdd` (M4b-1 R18 form `task <N>: <step>`):
  - `writing test (<k>/3)`
  - `checking`
  - `test fails`
  - `test passes`
  - `check timed out` (red and green; a red check that cannot start prints only the `<STATUS>` line)
  - `check failed` (green), `check passed` (green)
  - `judging`
  - `judge: genuine`
  - `judge: <n> findings`
  - `committed <short hash>` (red and green)
  - `no changes`
  - `implementing`
  - `test lines changed`
  - `fixing (<k>/2)`
  - `<STATUS>`

  plus R5's `baseline: …` lines. The final table is M4b-1 R18's, with engine `tdd` and no `kept:` lines. A DONE task normally shows `2 commit(s)`.
- R12. The exit code follows M4b-1 R19: 0 when every task is DONE or DONE_WITH_CONCERNS; 2 for the refusals of R1, R3 and M4b-1 R1, R3, R5; otherwise 1.
- R13. Cancel follows M4b-1 R20 for `plan`: running turns and checks stop; the current task is CANCELLED and later ones NOT_RUN; a commit that has started finishes; the table is printed; the tree and branch are kept; exit 1. A cancel during the baseline marks every task NOT_RUN and exits 1.
- R14. The workflow session follows M4b-1 R21 with title `workflow tdd <file>`. Permissions, trust, MCP, skills and agents follow M4b-1 R22 and R23.
- R15. (Follow-up) The arena teardown at the end of a task's steps runs with `std.Io` cancel protection blocked, so a pending `std.Io` cancel is not consumed by it and stays pending for the caller. This holds for `steps.runTask` and for `tdd`'s task runner.
- R16. (Follow-up) The command checks that the agents `general` and `explore` exist before it opens the workflow session. A missing one is a refusal under M4b-1 R5 with exit 2: "the agent <name> is not defined: workflows need general and explore". No session is made.
- R17. (Follow-up) When an `sdd` task is not approved and has no fix turns left, its note is "not approved after <n> reviews", where `<n>` is the number of review turns it had (1 to 3).
- R18. (Follow-up) A cancel after the last task of a `plan` run (between the last task's end and the table) exits 1, and has a test.
- R19. A fuzz target `workflow_red_diff` covers R9's parser and is registered with a seed corpus. The `workflow_plan` target also calls `parseWhole` (R2).
- R20. `docs/workflows.md` gets a `tdd` section: the command and its need for a check; the one-task file; the baseline; the step table of R7; the judge; the test guard and what it does not catch (a test weakened by changing code it calls, or a new test that is never run); NO_RED; and a table comparing `plan`, `sdd` and `tdd`. `cx workflow --help` and `cx --help` list `tdd`. The architecture spec's R39 row, §11 M4 row, `workflow/` module row and fuzz-target list name this spec and the new target.

## Design

### Units

| Unit | File | What it does | Depends on |
|---|---|---|---|
| command | `src/cli/workflow_cmd.zig` | parses `tdd` (R1), refuses `--no-check` and no check (R1, R3), checks the agents before the session (R16, replacing the `no_agents_text` path), runs `--dry-run` (R4); `usage_text` lists `tdd` | `workflow` |
| help and command tests | `src/cli/help.zig`, `src/cli/workflow_test.zig` | the help line `cx workflow plan|sdd|tdd <file>` and its test; R1, R3, R14, R16 command tests | — |
| one-task file | `src/workflow/plan_file.zig`: `parseWhole(a, bytes, stem, *Problem) Error!Plan` | R2: `parse`, and on `error.NoTask` with non-blank text, one task | — |
| engine | `src/workflow/tdd_engine.zig`: `run(c, plan, tree, runs) error{OutOfMemory}!Ending` | baseline (R5), then each task in order through `tdd_steps.runTask`, stopping at the first bad one; `Ending{ baseline_failed: bool }` | `tdd_steps`, `steps` |
| task steps | `src/workflow/tdd_steps.zig`: `runTask(c, task, tree, run) error{OutOfMemory}!void` | R7's table, R11's lines | `steps`, `red_diff`, `prompts`, `check`, `status`, `vcs` |
| red diff | `src/workflow/red_diff.zig`: `blocks(a, diff_text) ![]Block`, `Block{ path, lines }`, `guard(a, io, dir, blocks) !Guard`, `Guard{ ok: bool, message: []const u8 }`, `decodePath` | R9 | `shared` |
| shared step helpers | `src/workflow/steps.zig` | `turn`, `say`, `runCheck`, `fixOutput`, `gitEnded` become `pub`; `Kind` gains `test`, `judge` (judge runs `explore`); `runTask`'s arena teardown gets cancel protection (R15) | — |
| prompts | `src/workflow/prompts.zig` | `writeTest(a, task, tree, findings)`, `judge(a, task, tree, diff, check_output)`, `implementRed(a, task, tree, red_diff)`, `fixRed(a, task, tree, red_diff, check_output, findings)` | `agent` framing |
| status | `src/workflow/report.zig` | `Status.no_red` (R10); the baseline note line in `writeTable` | — |
| repo | `src/vcs/repo.zig` | `stage(g, a, dir)` (`git add -A` with settings), `diffCached(g, a, dir, base, cap) Diff`, `redDiff(g, a, dir, base, red) Error![]const u8` (R9's command, the whole text up to 1 MiB), `redMessage(a, number, title)` | `Git` |
| front door | `src/workflow/workflow.zig` | `Engine` gains `tdd`; `run` dispatches it and passes the baseline note to the table | — |
| fuzz | `src/workflow/fuzz.zig`, `tests/fuzz/targets.json`, `tests/fuzz/corpus/workflow_red_diff/` | R19 | `red_diff` |
| tests | `src/workflow/tdd_test.zig`, `src/workflow/red_diff.zig` tests, `tests/e2e/workflows.zig` | the Acceptance Criteria | `test_rig` |
| docs | `docs/workflows.md`, `README.md` workflow paragraph, architecture spec rows | R20 | — |

`test_rig.Rig.run` already takes an `Engine`; it gains `.tdd` and a scripted check that can pass or fail per call (the M4b-1 rig's check is a shell command, so a script that reads and bumps a counter file does this). The counter file lives in the rig's temp folder outside the repository and is passed by absolute path, so `git add -A` never stages it.

### Data flow of one task

1. `base` = the tree's HEAD. `tries = 0`, `fixes = 0`, `findings = []`.
2. Red loop: `tries += 1`; `writing test (tries/3)`; test turn with `findings`. Its status is read with `say`. On a bad status the task ends.
3. `checking`; `runCheck`. Passed → `test passes`; finding as R7; loop or NO_RED. Timed out → the same with the timeout finding. Start error → FAILED. Failed → `test fails`.
4. `stage`; `diffCached(base)`; `fixOutput` of the check (16 KiB, redacted); `judging`; judge turn; `readVerdict`. Approved → `judge: genuine`. Else `judge: <n> findings`, findings become the next try's `<findings>`, loop or NO_RED.
5. Red commit with `redMessage`; `committed <hash>`. Keep `red = HEAD`.
6. `redDiff(base, red)` → `red_diff.blocks`. Over 1 MiB → FAILED (R9).
7. `implementing`; implement turn with `repo.diff(base)` (64 KiB). Bad status → the task ends.
8. Green loop: `checking`; check. Failed → `check failed`; fix or CHECK_FAILED. Passed → `check passed`; `guard`. Guard fails → `test lines changed`; fix with its message, or FAILED "the test was changed". Guard passes → green commit; DONE or DONE_WITH_CONCERNS.

The cancel flag is looked at before every turn, check and commit, as in `steps.stepsOf`.

### Errors and edge cases

- The red check is the same command as the green check. A test turn that broke the build makes the check fail; the judge is what tells that from a genuine red.
- A judge turn that fails or is cancelled ends the task (R7); one that gives no verdict uses up a try.
- A test turn may edit non-test code. The guard only protects lines the red commit added; the judge sees the whole red diff and can refuse a "test" that also implements the feature.
- Lines the red commit removed or changed (for example a test helper it rewrote) are not guarded; only added blocks are.
- The guard compares bytes. Whitespace-only reformatting of a test line counts as a change.
- A red diff with no blocks (for example only deletions or binary files) passes the guard trivially; the judge has already approved the red.
- `git diff` output is read as bytes; paths are decoded only for reading files in the tree. An absolute path, a `..` component, a symlink anywhere on the path, or a file that is not regular counts as changed (R9), so the guard never reads outside the tree and never blocks on a FIFO or device.
- Git failures end the task FAILED with git's reason, redacted (`gitEnded`).

### Limits

| What | Limit |
|---|---|
| test tries per task | 3 |
| fix turns after the red commit | 2 |
| red diff read for the guard | 1 MiB (`vcs.Git`'s cap) |
| blocks kept from the red diff | 4,096 (R9) |
| file read by the guard | 4 MiB |
| names in the guard's message | 20 |
| judge's and implement turn's diff | 64 KiB (M4b-1 R26) |
| check output to a turn | 16 KiB (M4b-1 R10) |
| plan, task, check limits | as M4b-1 |

### Concurrency

`tdd` is sequential, like `plan`: one tree, one task at a time, one turn or check at a time. No new shared state.

## Acceptance Criteria

- R1 → `workflow_cmd` parse tests: `tdd` parses with each flag; `tdd --no-check` exits 2 with the exact message; an unknown engine prints "cx: the engine is plan, sdd or tdd"; no `NotYet` remains.
- R2 → `plan_file.parseWhole` tests (and the `workflow_plan` fuzz target calls it): a file with no heading and a `# Title` line gives task 1 "Title" with the whole body; with no `#` line the title is the stem; an empty or blank file is "no task"; a 65 KiB body is refused; a file with headings parses as `parse` does.
- R3 → Command test: `tdd` with no check chosen exits 2 with the message and makes no worktree; an untrusted detected check is refused as in M4b-1.
- R4 → e2e: `cx workflow tdd fixture.md --dry-run` prints the task lines, the check line and the steps line, exits 0, and leaves no `.worktrees`, no session and an empty fake provider log. A command test with no check chosen prints the "none" line and the needs-a-check line and exits 0.
- R5 → Engine tests: a passing baseline prints `baseline: checking` and `baseline: check passed` before the first task; a failing baseline gives every task NOT_RUN, the note line, a kept tree and exit 1, and no turn is requested.
- R6 → Engine tests with the fake provider: the test and implement turns offer `general`'s tools, the judge offers only `explore`'s; the judge's request holds a `<diff>` with the staged test and a `<check_output>`; the implement turn's request holds the red diff; child sessions have the four titles.
- R7 → `tdd` engine tests, one per row group:
  - red → genuine → green → DONE with 2 commits, messages `task 1: failing test: …` and `task 1: …`;
  - a test that passes, then a genuine red on try 2;
  - a red check that times out (finding in try 2's prompt, `check timed out` line), and one that cannot start (FAILED with the start error);
  - a judge turn that hits its step limit but gives a verdict;
  - a judge "no" with findings that reach try 2's prompt;
  - 3 tries without a genuine red → NO_RED, no commit, later tasks NOT_RUN;
  - a red check that fails and a judge that approves while nothing is staged (a flaky check) → NO_RED "the test turn changed nothing";
  - a bad test-turn status, a bad implement status, a failed judge turn;
  - check failing after 2 fixes → CHECK_FAILED with the red commit kept;
  - a fix that restores the guard;
  - a green that edits a red line twice → FAILED "the test was changed".
- R8 → Engine test: the judge's diff contains a new untracked test file (so it was staged).
- R9 → `red_diff` unit tests: blocks from a multi-file, multi-hunk diff; a path with a space (trailing TAB stripped); a quoted path with `\t` and an octal escape; a hunk with a removed `-- comment` line and an added `++ x` line; omitted hunk counts; a `\ No newline at end of file` line, and a block that is the file's last line without `\n`; `/dev/null`, binary and mode-120000 files; blank-only blocks dropped; garbage gives no blocks; 4,097 blocks ends FAILED with the note. Guard tests: passes with blocks moved within the file; fails when one line of a block changes, when the file is deleted, over 4 MiB, a symlink, under a symlinked folder, or a `../` path; the message's 20-name cap and `and <n> more`. An engine test runs with `diff.noprefix=true` in the user's git config (the repo's own config cannot hold it: cx's git safety check refuses it) and still finds the blocks, and one with a red diff over 1 MiB ends FAILED with the note before any implement turn.
- R10 → `report` tests: `NO_RED` label, not good, the exit code is 1, and the header counts it as not done.
- R11 → `tdd` engine tests compare stderr and stdout exactly for the DONE path and the NO_RED path.
- R12 → A test for each exit code of `tdd`.
- R13 → Engine tests: a cancel during the test turn, the red check, the judge, the implement turn and the green check each give CANCELLED for the task, NOT_RUN after, a printed table and exit 1; a cancel during the baseline gives all NOT_RUN and exit 1.
- R14 → Command test in `src/cli/workflow_test.zig`: the workflow session's title is `workflow tdd <file>` and its agent `workflow`.
- R15 → A unit test runs `steps.runTask` and `tdd_steps.runTask` with a pending `std.Io` cancel at the end of the task and checks the cancel is still pending afterwards.
- R16 → Command test: with `general` (then `explore`) defined as missing, the run exits 2 with the message and no session file exists.
- R17 → `sdd` engine test: a task not approved on its only review because the check used both fixes, ending with "not approved after 1 reviews"; and the existing 3-review test now expects "not approved after 3 reviews".
- R18 → `plan` engine test with a cancel point after the last task: exit 1, the task DONE, the table printed.
- R19 → `scripts/check-fuzz-registry.py` passes with `workflow_red_diff`, and `zig build fuzz` builds it.
- R20 → The docs test greps `docs/workflows.md` for `cx workflow tdd`, `NO_RED`, `baseline` and `test guard`; the help tests list `tdd`; the e2e docs test greps the updated architecture `workflow/` row; the e2e test "tdd is not available yet" is replaced by R4's.
- Architecture R39 → e2e: a full `cx workflow tdd` run with the fake provider and a shell-script check on a one-task fixture ends with exit 0 and two commits on `cx/wf-<stem>`, the first `task 1: failing test: …`.

## Risks

- **The judge is a model's opinion.** A lenient judge lets a broken-build red through; the green check will then pass once the build is fixed and the guard keeps the test, so the damage is a weak test, not a wrong commit. A strict judge that rejects compile errors would end every red in a compiled language as NO_RED, so R6 says a compile error whose only cause is the missing feature is genuine. Mitigation: the judge prompt names the false reds (a typo, a wrong import, a syntax error, a test of the wrong thing) and the genuine compile error, and the docs say what the judge is for.
- **The guard is byte-exact.** A formatter run by the implement turn can reflow test lines and fail the guard. Mitigation: the fix turn is told exactly which files to restore, and the docs recommend running formatters in the check, not in turns.
- **The guard cannot see a test weakened indirectly** (by changing the helper or the code under test it calls, or by the test no longer being run). Mitigation: documented in R20; the red commit is in the history for the user's review.
- **Baseline cost.** One extra check run per `tdd` run; for a slow check (`task ci` takes up to 20 minutes in this repo) that is significant. Accepted: without it, a red cannot be told from an old failure.
- **Tests in the same file as code (Zig).** A red block inside a `test` block in a source file is guarded like any other; the implement turn edits around it. Covered by the guard's "blocks moved within the file" test.
