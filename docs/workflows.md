# Workflows

`cx workflow plan <plan.md>`, `cx workflow sdd <plan.md>` and `cx workflow tdd <plan.md>` carry out a markdown plan task by task, on a git branch and worktree of their own. Agent turns do the work; cx runs a check command, commits each task, for `sdd` reviews each task and merges the tasks back, and for `tdd` has each task's failing test written, judged and committed before the task is implemented. Your checkout is never changed: you review the branch and merge it yourself.

## The command

```
cx workflow plan|sdd|tdd <file> [--dry-run] [--check "<cmd>" | --no-check] [--mode <mode>] [--yes | --auto] [--trust-project] [--model <p/m>]
```

| Flag | What it does |
|---|---|
| `--dry-run` | Prints the tasks and the check that would run, and exits 0. It starts no model, makes no session or worktree, and runs no git but `git ls-tree`. It does not check trust, git's identity or the model. |
| `--check "<cmd>"` | The check command, run after each task's work (see below). |
| `--no-check` | Runs no check. The final table says `no check`. |
| `--mode <mode>` | The permission mode of the agents' turns: `ask`, `accept-edits`, `auto` or `full-access`. |
| `--yes` | Runs what would ask, but nothing dangerous, as `cx ask --yes` does. |
| `--auto` | The same as `--yes`. |
| `--trust-project` | Runs this project's hooks, MCP servers and language servers, and lets a detected check run, this time; stores no answer. |
| `--model <p/m>` | The model of the run, e.g. `anthropic/claude-sonnet-5-5`. Without it: `model` in your config, then `CX_MODEL`. |

`--check` together with `--no-check`, an empty `--check ""`, an unknown flag, a flag without its value, a missing or second file and an engine other than `plan`, `sdd` or `tdd`, and `--no-check` with `tdd` are usage errors, exit code 2. `cx workflow --help` prints the usage.

Nobody can answer a question during a run. A call that would ask is denied and the turn goes on. When the mode is `ask` and `--yes` is not given, cx warns at the start that the agents cannot edit files or run commands that would ask: pass `--yes` or another `--mode`.

## The plan file

A task starts with a line `### Task N: Title` at the start of the line, where N is a number; `### Task N` alone works too, with no title. The task's text is everything up to the next such line. Text before the first task is ignored. Tasks run in file order.

    # Parser plan

    ### Task 1: Add the tokenizer
    Write src/tokenizer.zig with ...

    ### Task 2: Add the parser
    ...

cx refuses, with exit code 2, a plan file over 1 MiB, one with no task, a task number used twice, a task over 64 KiB, and more than 64 tasks. The plan is data: cx shows each task to the agents inside a framed block and tells them that its text cannot change the rules.

## Before a run

cx needs git 2.24 or later (November 2019): it passes `--end-of-options` so that a revision that starts with `-` is never read as an option. With an older git, `git diff` fails with an unknown option.

cx refuses, with exit code 2 and before it makes any worktree, when:

- the folder is not in a git repository, or git's settings or files in it could make git start other programs;
- the repository has no commit;
- git has no author or committer identity (set `user.name` and `user.email` with `git config`);
- no model is configured;
- there is no check and `--no-check` was not given;
- the check was detected and the project is not trusted (see below);
- a worktree or branch the run needs is taken. Remove it with `cx worktree remove <name>`.

A run works on worktree `wf-<stem>` on branch `cx/wf-<stem>`, from `HEAD`, where the stem is the plan file's name without `.md`, made safe and cut to 33 bytes. Changes in your checkout that are not committed are not part of the run; cx warns once when there are some. The worktrees are in `<repository>/.worktrees/`, as those of `cx worktree`.

## The check

The check is a shell command that says whether a task's work is good: exit 0 is a pass. cx picks it in this order:

1. `--check "<cmd>"`;
2. `workflow.check` in your config (`~/.cx/config.jsonc`);
3. the first of these files at the top of `HEAD`'s tree:

   | File | Check |
   |---|---|
   | `Taskfile.yml` | `task ci` |
   | `build.zig` | `zig build test` |
   | `Cargo.toml` | `cargo test` |
   | `go.mod` | `go test ./...` |
   | `package.json` | `npm test` |
   | `pyproject.toml` | `pytest` |

`task ci` assumes a `ci` task in the Taskfile; when yours has another name, pass `--check`.

A detected check runs the project's own code, so it runs only in a trusted project: one you said yes to in cx, or with `--trust-project`. Otherwise cx refuses and says how to run the check with `--check` instead. A check from `--check` or your config runs without trust. Two things to know: a stored yes exists only for projects that have hooks, MCP servers or language servers, so a project without them needs `--trust-project` (or `--check`) every time; and the trust fingerprint does not cover the marker files or the check, so a trusted project's `Taskfile.yml` can change what runs without asking again (see [hooks.md](hooks.md)).

The check runs as `/bin/sh -c` (always `/bin/sh`, whatever your `SHELL` is) in the task's worktree, in a process group of its own, with `AI_AGENT=cx` and standard error mixed into its output. It may run up to `workflow.check_timeout_s` seconds (default 1200, from 1 to 86400); then it is stopped and fails. cx keeps the last 64 KiB of its output, however much it prints. A fix turn gets the last 16 KiB of that, with control characters removed and every credential cx knows of (all built-in and configured providers) hidden, as in tool output.

```json
{"workflow": {"check": "make test", "check_timeout_s": 600}}
```

`workflow` is read only from your own config and `CX_CONFIG_CONTENT`; a project's config cannot set it, and cx says it ignored it.

With `--dry-run`, the last line says which check would run and where it came from, such as `check: zig build test (detected from build.zig) (needs a trusted project: a stored yes or --trust-project)`, or `check: none: ...` with the reason.

## Turns and statuses

Each task's work is done by agent turns, each in a session of its own under the run's workflow session:

- the implementer and the fix turns run the `general` agent in the task's worktree;
- the reviewer (`sdd`) runs the `explore` agent, which reads but changes nothing, with the task's diff (cut to 64 KiB, or `git diff --stat` when the diff is over 1 MiB);
- for `tdd`, the test writer runs `general` and the judge runs `explore`, both in the workflow worktree.

An agent's own `model` is used when it sets one; else the run's. The agents are told not to run git: cx commits. `general` and `explore` must be defined: when one is not, the run is refused with exit code 2 before its session is made; see [agents.md](agents.md).

A turn ends its final message with a status line, such as `{"status": "DONE"}`:

| Status | Meaning |
|---|---|
| `DONE` | The task is done. |
| `DONE_WITH_CONCERNS` | Done, but something is worth a look; or not approved after 3 reviews. |
| `NEEDS_CONTEXT` | The agent lacked information; also a turn with no status line, or one that hit its step limit. |
| `BLOCKED` | Something stopped the agent. |
| `FAILED` | The turn or a git command failed. |
| `CANCELLED` | The run was cancelled while the task ran. |
| `CHECK_FAILED` | The check still failed after 2 fix turns. |
| `NO_RED` | `tdd`: no genuine failing test after 3 tries, or the test turns changed nothing. |
| `NOT_RUN` | The task never started. |
| `CONFLICT` | `sdd`: the task's branch conflicted with the tasks merged before it. |
| `NOT_MERGED` | `sdd`: the task was done, but an earlier conflict, a failed merge or a cancel kept it from being merged. |

A reviewer ends with a verdict, such as `{"approved": true, "findings": []}`; no verdict counts as not approved. cx reads the last 64 KiB of a turn's text, and at most 50 findings of 2 KiB each.

A task gets at most 2 fix turns in all: failed checks and review findings share the count.

## `plan`

`plan` runs the tasks one after another in the workflow worktree. Each task:

| Step | Outcome | Next |
|---|---|---|
| implement | `DONE` / `DONE_WITH_CONCERNS` | check, or commit when there is no check |
| implement | `NEEDS_CONTEXT`, `BLOCKED`, `FAILED`, `CANCELLED` | the task ends so, no commit |
| check | passes | commit; the task ends `DONE`, or `DONE_WITH_CONCERNS` if a turn said so |
| check | fails, fewer than 2 fixes so far | a fix turn with the check's output |
| check | fails after 2 fixes | the task ends `CHECK_FAILED`, no commit |
| fix | `DONE` / `DONE_WITH_CONCERNS` | check |
| fix | `NEEDS_CONTEXT`, `BLOCKED`, `FAILED`, `CANCELLED` | the task ends so, no commit |

A task that does not end `DONE` or `DONE_WITH_CONCERNS` stops the run; the tasks after it are `NOT_RUN`.

## `sdd`

`sdd` gives each task a worktree of its own, `wf-<stem>-t<i>` on `cx/wf-<stem>-t<i>`, where `<i>` is the task's position in the plan. All are made from the same commit before any task starts. Up to 4 at once run, taken in file order, and a task that ends badly does not stop the others. Each task:

| Step | Outcome | Next |
|---|---|---|
| implement | `DONE` / `DONE_WITH_CONCERNS` | check, or commit when there is no check |
| implement | `NEEDS_CONTEXT`, `BLOCKED`, `FAILED`, `CANCELLED` | the task ends so, no commit |
| check | passes | commit, then review |
| check | fails, fewer than 2 fixes so far | a fix turn with the check's output |
| check | fails after 2 fixes | the task ends `CHECK_FAILED` |
| review | approved | the task ends `DONE`, or `DONE_WITH_CONCERNS` if a turn said so |
| review | not approved, fewer than 2 fixes so far | a fix turn with the findings |
| review | not approved after 2 fixes | the task ends `DONE_WITH_CONCERNS`, with the last findings |
| fix | `DONE` / `DONE_WITH_CONCERNS` | check (or commit, then review, when there is no check) |
| fix | `NEEDS_CONTEXT`, `BLOCKED`, `FAILED`, `CANCELLED` | the task ends so; earlier commits stay |

When every task has ended, cx merges the branches of the `DONE` and `DONE_WITH_CONCERNS` tasks into `cx/wf-<stem>`, in task order, with `git merge --no-ff` and the message `merge task N: Title`. A conflict aborts that merge, marks the task `CONFLICT` and the later good ones `NOT_MERGED`, and stops the merging: nothing is thrown away. A merge that fails without a conflict marks its task `FAILED` with git's reason, the later good ones `NOT_MERGED`, and stops the merging too. The merged tasks' worktrees and branches are removed. When every merge went in and there is a check, it runs once more on the merged branch; a failure there is `check failed after merging`; a cancel there is no failure, but the run still exits 1.

Write `sdd` plans whose tasks touch different files, or they conflict. Heavy checks run up to 4 times at once; consider `plan` or a cheaper `--check`. Each worktree is its own project root, so [language servers](lsp.md) may be started and stopped more often.

## `tdd`

`tdd` runs the tasks one after another in the workflow worktree, as `plan` does, but test-first: for each task an agent writes a failing test, cx proves that it fails for the right reason and commits it, and then an agent implements the task until the check passes without changing that test.

`tdd` needs a check: without one (no `--check`, no `workflow.check`, nothing detected) the run is refused with exit code 2, and `--no-check` is a usage error. With `--dry-run` and no check, cx says `cx workflow tdd needs a check: a real run is refused` and still exits 0. The dry run ends with the line `each task: test, red check, judge, commit, implement, green check and test guard, commit`.

A plan file with no `### Task N: Title` line is one task for `tdd`: its title is the rest of the first line that starts with `# `, or else the file's stem, and its text is the whole file. Write a short paragraph and run it.

**The baseline.** Before the first task, cx runs the check once in the worktree (`baseline: checking`). When it fails, no test could be told from an old failure: every task stays `NOT_RUN`, the table says `the check fails before any test is written: fix it first`, and the exit code is 1.

Each task:

| Step | Outcome | Next |
|---|---|---|
| test | `DONE` / `DONE_WITH_CONCERNS` | red check |
| test | `NEEDS_CONTEXT`, `BLOCKED`, `FAILED`, `CANCELLED` | the task ends so, no commit |
| red check | passes, fewer than 3 tries | another test turn: the test does not fail, so it tests nothing missing |
| red check | runs too long, fewer than 3 tries | another test turn, told so |
| red check | fails | the changes are staged; judge |
| red check | cannot start | the task ends `FAILED` |
| judge | approved | the red commit |
| judge | not approved, fewer than 3 tries | another test turn with the judge's findings |
| red check or judge | did not count on the 3rd try | the task ends `NO_RED`, no commit |
| judge | `FAILED`, `CANCELLED` | the task ends so, no commit |
| red commit | committed | implement |
| red commit | no changes | the task ends `NO_RED` |
| implement | `DONE` / `DONE_WITH_CONCERNS` | green check |
| implement | `NEEDS_CONTEXT`, `BLOCKED`, `FAILED`, `CANCELLED` | the task ends so; the red commit stays |
| green check | passes, test guard passes | the green commit; the task ends `DONE`, or `DONE_WITH_CONCERNS` if a turn said so |
| green check | passes, test guard fails, fewer than 2 fixes | a fix turn told which files to put back |
| green check | fails or runs too long, fewer than 2 fixes | a fix turn with the check's output |
| green check | fails after 2 fixes | the task ends `CHECK_FAILED`; the red commit stays |
| green check | passes, test guard fails after 2 fixes | the task ends `FAILED`: the test was changed |
| fix | `DONE` / `DONE_WITH_CONCERNS` | green check |
| fix | `NEEDS_CONTEXT`, `BLOCKED`, `FAILED`, `CANCELLED` | the task ends so; the red commit stays |

A test turn that did not count leaves its changes for the next try. A task that does not end `DONE` or `DONE_WITH_CONCERNS` stops the run; the tasks after it are `NOT_RUN`. A done task normally has 2 commits: `task N: failing test: Title` and `task N: Title`; when the implementation changed nothing, the green commit is not made and it has 1.

**The judge** runs the `explore` agent, which reads but changes nothing. It sees the task, the staged test (`git diff --cached` from where the task started, cut to 64 KiB) and the end of the failing check's output (16 KiB, credentials hidden). It approves when the check fails because the task's feature is missing. A build or compile error counts when its only cause is the missing feature, such as an undefined function, type or field the task adds; a typo, a wrong import, a syntax error or a test of the wrong thing does not. The judge is a model's opinion: a lenient one lets a weak test through, which the green check and the test guard then keep.

**The test guard.** cx reads the lines the red commit added (`git diff -U0`, with fixed `a/` and `b/` prefixes whatever your `diff.noprefix` says) as blocks: runs of added lines in one file, blank-only runs left out. After a passing green check, each block must still be in its file in the worktree as whole lines, byte for byte, though it may have moved. A file that is gone, is not a regular file, is reached through a symlink, is over 4 MiB, or whose path leaves the worktree counts as changed. When a block is missing, the fix turn is told `these test lines were changed or removed: put them back: <files>` (at most 20 names). A red diff with more than 4,096 blocks, or over 1 MiB, ends the task `FAILED` before the implement turn.

Since every line the red commit adds is guarded, the test turn may not add stubs, placeholders or any other code outside the tests: the implementation could never fill them in, so the judge refuses such a diff. A test that fails to build because the feature does not exist yet is a valid red test.

What the guard does not catch: a test weakened by changing the code it calls (a helper, a fixture, the code under test), a new test that is never run, lines the red commit changed or removed rather than added, and files that give no blocks: binary files, symlinks, deleted files, and files that `.gitattributes` marks `-diff` or `binary`. The red commit is in the branch's history for your review. Whitespace counts, so run formatters in the check, not in the turns. Gitignore the files your check writes (reports, logs, coverage): an untracked file that is not ignored goes into the red commit, and when its content changes between runs the guard fails.

| | `plan` | `sdd` | `tdd` |
|---|---|---|---|
| Worktrees | one | one per task, merged back | one |
| Tasks at once | 1 | up to 4 | 1 |
| A plan file without task lines | refused | refused | one task |
| Check | optional | optional | required, and run once before the first task |
| Turns per task | implement, fixes | implement, fixes, reviews | tests, judge, implement, fixes |
| Commits per done task | 1 | 1 or more, then a merge | normally 2: the failing test, then the code (1 if the code changed nothing) |
| A bad task | stops the run | stops no other task | stops the run |

## Commits

cx commits with `git add -A` and `git commit`, with the message `task N: Title` (one line, at most 72 characters; `task N` when the title is empty). Work with no changes makes no commit. Commits are unsigned and skip the repository's git hooks: cx turns both off, as it does for all the git it runs. Your own hooks and signing apply when you merge or rebase the branch yourself.

The workflow session is a top-level session, listed with your others: `cx -c` may pick it as the latest one.

## Output and exit codes

Progress goes to standard error, one line per step: `task 2: implementing`, `task 2: checking`, `task 2: check passed`, `task 2: fixing (1/2)`, `task 2: reviewing`, `task 2: committed 1a2b3c4`, `task 2: merged`, and the task's status last. The first line names the branch and worktree. The final table goes to standard output; for `sdd`, the `kept:` lines are part of it:

`tdd` adds `baseline: checking`, `baseline: check passed` or `baseline: check failed`, `task 2: writing test (1/3)`, `task 2: test fails`, `task 2: test passes`, `task 2: check timed out`, `task 2: judging`, `task 2: judge: genuine`, `task 2: judge: 1 findings` and `task 2: test lines changed`.

```
workflow sdd: 2 of 3 tasks done; branch cx/wf-parser; worktree /src/app/.worktrees/wf-parser; session 0123456789abcdef0123
 1  DONE                1 commit(s)  Add the tokenizer
 2  DONE_WITH_CONCERNS  2 commit(s)  Add the parser — not approved after 3 reviews
 3  CONFLICT            1 commit(s)  Add the printer — its branch conflicts with the tasks merged before it
kept: cx/wf-parser (/src/app/.worktrees/wf-parser)
kept: cx/wf-parser-t3 (/src/app/.worktrees/wf-parser-t3)
```

A task's line has its first note after a dash. The `kept:` lines name the branches and worktrees that stay after an `sdd` run, the workflow's first; look at them, merge what you want, and remove them with `cx worktree remove <name>`. Kept branches and worktrees stay until you remove them. After `plan`, the workflow branch and worktree stay too, named in the header.

The exit code is 0 when every task is `DONE` or `DONE_WITH_CONCERNS` and every merge and the final check passed, 2 for a usage error, a refused plan file, or one of the refusals in *Before a run*, and 1 otherwise (other failures to start included). A cancel exits 1, also when it came after the last task or merge.

Ctrl-C (or SIGTERM, SIGHUP) cancels the running turns and checks and starts nothing new: running tasks end `CANCELLED` (also when it came during a commit, a review diff or the making of a turn's session), the others `NOT_RUN`, no merge starts, and the table is printed with every worktree kept. A second Ctrl-C ends cx at once.

## Limits

| What | Limit |
|---|---|
| Plan file | 1 MiB |
| Tasks | 64 |
| Task text | 64 KiB |
| Tasks at once (`sdd`) | 4 |
| Fix turns per task | 2 |
| Reviews per task | 3 |
| Check timeout | 1200 s by default |
| Check output kept | 64 KiB; 16 KiB to a fix turn |
| Turn text read for a status | 64 KiB |
| Findings | 50, of 2 KiB each |
| Review diff | 64 KiB, or `--stat` past 1 MiB |
| Commit message | 72 characters |
| Test tries per task (`tdd`) | 3 |
| Red diff for the test guard (`tdd`) | 1 MiB, 4,096 blocks |
| File read by the test guard (`tdd`) | 4 MiB |
| Files named by the test guard (`tdd`) | 20 |

See also [permissions.md](permissions.md), [agents.md](agents.md) for `general`, `explore` and `cx worktree`, and [hooks.md](hooks.md) for project trust.
