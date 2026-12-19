# cx M4b-1: Workflows `plan` and `sdd` Design

## Goal

`cx workflow plan|sdd <plan.md>` carries out a markdown plan, task by task, on its own git branch and worktree. Agent turns implement each task, cx runs a check command, and cx commits each task. `plan` runs the tasks in order. `sdd` runs them in parallel in one worktree per task, reviews each task, and merges them back. The user reviews and merges the branch. This closes the `plan` and `sdd` half of architecture-spec R39. `tdd` is M4b-2.

## Context

- **Architecture spec** (`docs/orchestration/specs/2026-12-11-cx-architecture-design.md`):
  - R39 reads "`cx workflow tdd|sdd|plan <spec.md> [--dry-run] [--auto]` runs otto-equivalent engines". Its acceptance criterion: "`cx workflow sdd fixture.md --dry-run` lists 3 tasks. A conflicting fixture stops with the branch kept."
  - §2 lists `workflow/` as "tdd/sdd/plan engines driving `agent.runTurn`", entry `Workflow.run(kind, spec, opts)`, depending on agent, subagent and vcs. §11's M4 row is "M4a: LSP diagnostics, done; workflows" (R37, R39).
  - Where this spec and the architecture spec differ, this spec governs:
    - the argument is a plan file;
    - `tdd` is left to M4b-2;
    - `--auto` is another name for `--yes`;
    - `workflow` also depends on `runtime`, `session`, `config`, `permissions`, `tools` (`git_files.checkAt`, `shellPath`), `gateway` (redaction) and `shared`;
    - the M4 fuzz target is `workflow_plan` (with `workflow_status`), not `sdd_spec_parse`.
- **Otto** (`../otto/docs/guide/workflows.md`, `../otto/crates/otto-workflow/src/{plan,sdd,ledger,verify}.rs`). cx takes these behaviors from otto:
  - the plan format: `### Task N: Title` at column 0, and a duplicate index is an error;
  - the implementer's status line `{"status": …}`, with values DONE, DONE_WITH_CONCERNS, NEEDS_CONTEXT and BLOCKED;
  - the reviewer's verdict `{"approved": bool, "findings": [string]}`;
  - the last JSON object that parses wins, and no status line means NEEDS_CONTEXT;
  - `plan` stops on a blocker;
  - `sdd` gets a bounded review-and-fix loop;
  - `--dry-run` reads only the plan.

  cx departs from otto on purpose:
  - Every run gets its own branch and worktree, and cx commits each task, where otto applies unstaged changes or has agents commit.
  - The check command is named or detected for any toolchain, and a run with no check refuses to start. Otto's gate is cargo-only and passes vacuously.
  - An `sdd` merge conflict stops the run with the branches kept, as R39 says.
  - There is no sqlite ledger; the sessions and the final table are the record.
  - A review with no verdict counts as "not approved" (and leads to a fix turn), where otto makes it NEEDS_CONTEXT.

  cx ports no otto code.
- **`cx ask`** (`src/cli/ask_cmd.zig`):
  - `parseAskArgs`, then `execute(ctx, a, out, err)`, which calls:
    1. `runtime.Runtime.initWith(gpa, io, env, cwd, err)`;
    2. the private `installCancelSignals(&rt.cancel)`;
    3. `rt.permissions.setMode`;
    4. `rt.hooks.setProjectRuns(io, a.trust_project or rt.trust_answer == true)` and `rt.lsp.setTrusted(…)`;
    5. `rt.startMcp()`, `skills.find`, `rt.findAgents()`;
    6. the model precedence: flag, then session, then agent, then `cfg.model`, then `CX_MODEL`;
    7. `runtime.Conversation.open`;
    8. `var rig: runtime.TurnRig; rig.init(rt, Parts{…, yes})`, `rig.prepare(arena)` (which calls `rt.prepareToolsFor(a, conv, cancel)`), `agent.runTurn`;
    9. `rt.shutdownServers()` and `restoreCancelSignals()` in the defer.
  - `askPermission` returns `.deny_noninteractive`.
  - `exitCode(status)`: done is 0, denied or blocked is 2, failed or cancelled is 1.
  - `Ui` is the plain or JSON sink.
- **Runtime** (`src/runtime/`):
  - `startMcp(self) !void`, `findAgents(self) !void`, `prepareToolsFor(self, a, conv: *Conversation, cancel) !?[]const u8` (the registry for a conversation, MCP tools included); `Conversation.open(store, root, Choice{new: model | newest | id}, diag)`.
  - `lsp.max_servers = 4` per runtime, with slots keyed by (server, root).
  - `Runtime` fields: `cfg, gw, store, tool_state, permissions, registry, hooks, trust_answer, cancel, mcp, lsp, agents, root, cwd`.
  - `turn_rig.zig` `TurnRig`/`Parts{conv, surface, model, agent, cancel, cwd, permissions, tool_state, skills, yes}` always sets `turn.root = rt.root`.
  - A comptime assert (`runtime.zig` ~line 105) keeps `shared.process.max_groups` (512) at or above `(1 + subagent.max_children) * (2 * tools.max_shell_jobs + 1 + hooks.max_parallel + 1) + max_runtimes * (hooks.max_parallel + mcp.max_servers + lsp.max_servers)`.
- **Subagents** (`src/subagent/`):
  - `runner.zig` `Runner.runChild` (private, ~lines 300–380) builds a child `agent.Turn`. It is the parent's turn with:
    - `root = cwd = tree.path` and `places = tree.places` for a worktree;
    - its own `tools.State`, history, gauge and session (`store.createChildIn(root, model, session.ChildOf{parent, agent, title, worktree, worktree_path, worktree_id})`);
    - `running.apply(&child, max_steps)`, then `agent.runTurn`.

    Its private `finalText(messages)` gives the last non-blank assistant text.
  - `Runner.init`/`deinit` are public, but `prepare`, `run` and `runChild` are private: a child is reached only through a model's `task` call. `runChild` takes everything from the parent turn (`gw`, `cfg`, `registry`, `mcp`, `hooks`, `skills`, `diagnoser`, `permissions`, `yes`, the parent session id), offers the tools of `offer.Both{parent agent, child agent}`, joins both agents' rules, and reports through `child_surface.Shared` (a lock that keeps concurrent children's events in order, and the `nobody` flag).
  - `defs.zig`:
    - `max_children = 4`.
    - The built-ins are `build` (every tool), `general` (every tool, no `task`), and `explore` (`read`, `glob`, `grep`, `read_tool_result`, no `task`).
  - `worktree_task.zig` `Tree{name, path, id, dirty_source, places, secrets}`, plus `start`, `end` and `drop`.
- **vcs** (`src/vcs/`):
  - `Git{gpa, io, env, safe, cancel, secrets, timeout_ms = 30_000, why}`:
    - `run(arena, dir, args, kind) Error![]const u8` (exit 0 only) and `exec(…, ok) Error!Out{code, stdout}`;
    - each call has a cleaned environment, `AI_AGENT=cx`, git hooks and fsmonitor off by `-c`, stdout over 1 MiB fails the call ("wrote more than 1 MiB"), and `Error = {OutOfMemory, Canceled, Failed, NotARepository}` with the text in `why`;
    - the runner's `tree_mutex` comment: removing a worktree can delete `.git` folders while another git command's safety check walks them, so tree removal must not overlap other git commands on the repository.
  - `Worktrees`:
    - `open(arena, git, project_root)`;
    - `create(requested) Error!Made{name, path, branch, dirty_source, id}`, at `<main>/.worktrees/<name>` on branch `cx/<name>` from HEAD; names come from `names.zig` (≤ 40 bytes); a taken name gets `-2` … `-50` (`freeName`);
    - `find`, `changes(name) Changes{files, commits}`, `remove(name, force)` (also `branch -D`), `exclude()`.
  - There is no commit, merge or `rev-parse` helper; callers write `git.run` inline.
- **Processes** (`src/shared/process.zig`):
  - `runSplit(gpa, io, RunOptions{argv, cwd, env, timeout_ms, cancel, max_output_bytes, …}, caps) !SplitResult{exit_code, signaled, timed_out, cancelled, stdout, stderr, stdout_cut, stderr_cut}` keeps the first bytes of each stream up to its cap and drops the rest. `run` (combined) puts stdout before stderr and sends SIGTERM to the group when output passes `max_output_bytes`. Neither keeps the tail of a long output. `process.zig` is 1,207 lines.
  - `shared/git_env.settings` forces `gpg.program=/dev/null` (and the openpgp, x509 and ssh variants), so a commit with `commit.gpgsign=true` (allowed in repository config by `permissions/git_repo.zig`, and passed through from global config) fails.
  - Each run gets its own process group, killed on timeout or cancel, and `AI_AGENT=cx`.
  - `tools.shell_tool.shellPath(env)` returns `$SHELL` if absolute, else `/bin/sh`.
- **Trust** (`src/hooks/`):
  - `Hooks.hasProject()`, `setProjectRuns`.
  - `Runtime.trust_answer: ?bool` is a stored answer for the project's fingerprint (hooks, MCP servers, language servers). It is looked up only when `hasProject()`, so a project with nothing to trust never has a stored "yes".
  - `cx ask --trust-project` trusts for that run only.
- **Config** (`src/config/`):
  - `load.zig` `mergeText` takes user layers (`takeUser`) and project layers (`takeProject`).
  - `agent_rules.takeProject` removes a user-only key from a project layer with the warning `"<path>: ignored default_agent (not allowed in project config)"`.
  - `types.zig` `Config`; `schema.zig`; `task schema`.
- **Prompt framing:** `src/agent/prompt.zig` `writeAttr` (escapes `"`, `&`, `<`, `>`, control bytes as `?`) and `writeDefused` (writes the `<` of a closing tag as `&lt;`) are private.
- **Tests:**
  - `tests/e2e/harness.zig` `Project` runs the built binary against the fake provider, with temp HOME and CX_HOME and `CX_NO_KEYCHAIN=1`;
  - `vcs.testing` makes temp repositories;
  - `tests/fuzz/targets.json` registers the fuzz targets.

## Scope and Non-Goals

- In:
  - `cx workflow plan` and `cx workflow sdd`, with `--dry-run`, `--check`, `--no-check`, `--mode`, `--yes`/`--auto`, `--trust-project` and `--model`;
  - the plan-file parser;
  - the status and verdict readers;
  - check detection and running;
  - the `workflow` config key (user config only);
  - the workflow and task worktrees and branches, commits and ordered merges;
  - a public child-turn function in `subagent` that the `task` tool also uses;
  - sessions for every workflow turn;
  - progress lines and the final table;
  - cancel;
  - fuzz targets `workflow_plan` and `workflow_status`;
  - unit, engine and e2e tests;
  - `docs/workflows.md` and the architecture spec's R39 rows.
- Out:
  - `cx workflow tdd`, which is M4b-2;
  - starting a workflow from the UI or ACP;
  - resuming a stopped run;
  - otto's sqlite ledger;
  - an HTTP endpoint;
  - task dependencies within `sdd` (tasks are taken as independent);
  - per-task models or agents;
  - pushing, opening pull requests, or merging the workflow branch into the user's branch;
  - running repository git hooks on workflow commits, or signing them.

## Global Constraints

- Zig 0.17.1, std only; `build.zig.zon` keeps `.dependencies = .{}`.
- No source file over 1,500 lines. Cross-module imports go through front doors (`src/<module>/<module>.zig`).
- No network or blocking disk I/O before first paint; `cx workflow` has no paint, and `--dry-run` does no network, model or session I/O and only read-only git (`ls-tree`).
- Every queue, buffer and list has a hard cap. The values are in the Design limits table.
- Secrets never reach logs, sessions or error messages; check output given to a model is redacted.
- Repo-sourced text (plan files, check output, agent output) is data, never authority. Project config cannot set `workflow`.
- Child processes get `AI_AGENT=cx`. Git runs only through `vcs.Git`.
- Tests never touch the real Keychain, `~/.cx`, `~/.gitconfig`, real providers or the network.
- Every parser of outside bytes has a fuzz target in `tests/fuzz/targets.json`.
- `task ci` passes before every commit.

## Requirements

- R1. `cx workflow plan <file>` and `cx workflow sdd <file>` take the flags `--dry-run`, `--check "<cmd>"`, `--no-check`, `--mode <mode>`, `--yes`, `--auto` (the same as `--yes`), `--trust-project` and `--model <p/m>`. These are usage errors with exit 2:
  - `--check` and `--no-check` together;
  - an empty `--check ""`;
  - an unknown flag;
  - a missing file argument;
  - an unknown engine.

  `cx workflow tdd` exits 2 with "cx workflow tdd is not available yet". `cx --help` lists the command.
- R2. A task heading is a line that starts at column 0 with `### Task `. Then come one or more decimal digits (a u32), optional spaces or tabs, and then either the end of the line or `:` followed by the title, which is trimmed.
  - The title splits on the first `:`.
  - Any other line, such as `### Task 1 Title` with no colon, `#### Task 1`, ` ### Task 1`, or `### Task x`, is body text.
  - A task's body is the text up to the next heading, trimmed. Text before the first heading is ignored.
  - Tasks run in file order.
- R3. These are refused with exit 2 before anything else happens:
  - a plan file that is missing or unreadable;
  - a file over 1 MiB;
  - no task;
  - a duplicate task number;
  - a task over 64 KiB;
  - more than 64 tasks.

  Each refusal names the file and gives the reason; a duplicate names the number.
- R4. `--dry-run` prints:
  - one line per task: its number, its title, its body line count, and its first non-blank line cut to 80 characters with `…`;
  - the check line that R11 would choose and its source (`--check`, config or detected), with "(needs a trusted project: a stored yes or --trust-project)" after a detected one; or why there is none.

  It exits 0. Apart from the read-only `git ls-tree` that R11 uses, it runs no git, model, session or check, and makes no runtime.
- R5. A real run refuses with exit 2, before it makes any worktree, when any of these holds:
  - the directory is not in a git repository, or the repository fails git's safety check (`vcs.unsafe_text`);
  - the repository has no commit;
  - git has no author or committer identity (`git var GIT_AUTHOR_IDENT` or `git var GIT_COMMITTER_IDENT` fails);
  - no model is configured;
  - no check is chosen and `--no-check` was not given;
  - a detected check is not allowed under R12;
  - any worktree name or branch the run needs (R6, R16) is already taken. The message names it and says to remove it with `cx worktree remove <name>`.
- R6. The run's stem is the plan file's name without `.md`, made safe by `vcs.names`. It is cut to 33 bytes and then stripped of trailing `-`, so `wf-<stem>-t64` fits the 40-byte name limit and never holds `--`. A real run makes worktree `wf-<stem>` on branch `cx/wf-<stem>` from HEAD, with exactly these names: a taken name is refused under R5, never given a suffix.
  - When the user's checkout has uncommitted changes, cx warns once that they are not part of the run.
  - cx prints the branch and the worktree path first.
- R7. These are the agent turns:
  - **Implementer:** runs the `general` agent. Its root, cwd and permission places are the task's tree. Its prompt holds the task text in a framed block (R25) and asks for a status line.
  - **Fix:** runs `general` with the task text, plus the check output and/or the review findings.
  - **Reviewer:** runs `explore` on the task's tree with the task text and the task's diff (R26).

  Agents are told not to run git; cx commits (R9). Each turn's model is the agent's own `model` if it sets one, else the run's model (`--model`, then config `model`, then `CX_MODEL`).
- R8. The status of a turn comes from the last JSON object in its final text that parses as `{"status": S}`, where S is DONE, DONE_WITH_CONCERNS, NEEDS_CONTEXT or BLOCKED.
  - A turn whose result is done, `denied_noninteractive` or `blocked` is read this way.
  - No such object gives NEEDS_CONTEXT, with the note "no status line".
  - A turn that fails gives FAILED, one that is cancelled gives CANCELLED, and one that hits its step limit gives NEEDS_CONTEXT with the note "step limit".

  A verdict is the last object that parses as `{"approved": bool, "findings": [string]}`. No verdict means not approved, with the note "no review verdict".

  Only the last 64 KiB of the text is read. At most 50 findings are kept, each cut to 2 KiB.
- R9. When a step below says "commit", cx runs `git add -A` and then `git commit` in the tree, with the message `task N: Title`, made one line and cut to 72 characters. Both commands run with `-c commit.gpgsign=false -c gc.auto=0 -c maintenance.auto=false -c rerere.enabled=false`.
  - Work with no changes makes no commit and gets the note "no changes".
  - A failed commit ends the task as FAILED with git's reason.
  - Work that is not committed stays in the task's tree.
- R10. A fix turn for a failed check gets the last 16 KiB of the check's output. The output is sanitized of control characters (line breaks and tabs kept), and secrets are redacted as in tool output.
- R11. The check is chosen in this order:
  1. `--check`;
  2. `workflow.check` from user config;
  3. the first of these files in the top level of HEAD's tree (`git ls-tree --name-only HEAD`):
     - `Taskfile.yml` → `task ci`
     - `build.zig` → `zig build test`
     - `Cargo.toml` → `cargo test`
     - `go.mod` → `go test ./...`
     - `package.json` → `npm test`
     - `pyproject.toml` → `pytest`
  4. none.
- R12. A detected check runs only when the project is trusted, meaning a stored "yes" or `--trust-project`. Otherwise R5 refuses with: "the check `<cmd>` was detected from the project's files and runs its code: pass --check \"<cmd>\" to run it, or --trust-project". A check from `--check` or user config runs without trust.

  The docs say two more things:
  - a stored "yes" exists only for projects that have hooks, MCP servers or language servers;
  - the trust fingerprint does not cover the marker files or the check.
- R13. The check runs as `/bin/sh -c "exec 2>&1\n<cmd>"` (always `/bin/sh`, whatever `$SHELL` is) in the task's tree, in its own process group, with `AI_AGENT=cx`.
  - The timeout is `workflow.check_timeout_s` (default 1200, range 1–86400).
  - cx keeps only the last 64 KiB of its output. Output past that is dropped from the front and never kills the check or fails it.
  - A timeout or a non-zero exit is a failure. Ctrl-C kills the group.
- R14. The `workflow` key is `{"check": string, "check_timeout_s": integer}`. It is taken only from user layers (`~/.cx/config.jsonc`, `CX_CONFIG_CONTENT`). In a project layer it is removed with the warning `"<path>: ignored workflow (not allowed in project config)"`. The schema describes it, and `task schema` is current.
- R15. `plan` takes the tasks in order in the workflow tree. Each task follows this table; "fixes" counts the fix turns so far, at most 2.

  | Step | Outcome | Next |
  |---|---|---|
  | implement | DONE / DONE_WITH_CONCERNS | check, or commit when there is no check |
  | implement | NEEDS_CONTEXT, BLOCKED, FAILED, CANCELLED | the task ends with that status, no commit |
  | check | passes | commit; the task ends DONE, or DONE_WITH_CONCERNS if any turn said so |
  | check | fails, fixes < 2 | a fix turn with the check output |
  | check | fails, fixes = 2 | the task ends CHECK_FAILED, no commit |
  | fix | DONE / DONE_WITH_CONCERNS | check |
  | fix | NEEDS_CONTEXT, BLOCKED, FAILED, CANCELLED | the task ends with that status, no commit |

  A task that ends with anything but DONE or DONE_WITH_CONCERNS stops the run, and the tasks after it are NOT_RUN.
- R16. At the start, `sdd` makes worktree `wf-<stem>-t<i>` on branch `cx/wf-<stem>-t<i>` for each task, where `<i>` is the task's 1-based position in the plan (1–64, whatever its number), from the same commit as the workflow branch.
  - All trees are made before any task starts.
  - Up to 4 tasks run at once, started in file order.
  - Each task follows this table. "fixes" counts the fix turns so far, at most 2 per task in all, so a task gets at most 3 reviews.

  | Step | Outcome | Next |
  |---|---|---|
  | implement | DONE / DONE_WITH_CONCERNS | check, or commit when there is no check |
  | implement | NEEDS_CONTEXT, BLOCKED, FAILED, CANCELLED | the task ends with that status, no commit |
  | check | passes | commit, then review |
  | check | fails, fixes < 2 | a fix turn with the check output |
  | check | fails, fixes = 2 | the task ends CHECK_FAILED; this round's work is not committed |
  | review | approved | the task ends DONE, or DONE_WITH_CONCERNS if any turn said so |
  | review | not approved, fixes < 2 | a fix turn with the findings |
  | review | not approved, fixes = 2 | the task ends DONE_WITH_CONCERNS, and its notes hold the last findings |
  | fix | DONE / DONE_WITH_CONCERNS | check (or commit, then review, when there is no check) |
  | fix | NEEDS_CONTEXT, BLOCKED, FAILED, CANCELLED | the task ends with that status; earlier commits stay, the new work is not committed |

  A task that ends badly does not stop the others.
- R17. Merging starts only after every `sdd` task has ended. cx merges the branches of the DONE and DONE_WITH_CONCERNS tasks into the workflow branch, in task order, with `git merge --no-ff -m "merge task N: Title"` and R9's `-c` settings.
  - **Conflict:** cx runs `git merge --abort`, marks that task CONFLICT and the later mergeable tasks NOT_MERGED, and stops merging.
  - **What is kept:** the workflow tree, and the trees and branches of conflicted, unmerged and failed tasks. The final output names them.
  - **What is removed:** the trees and branches of merged tasks, after all merging ends.
  - **Final check:** when every merge succeeds and a check is set, cx runs the check once in the workflow tree. A failure is reported as "check failed after merging" and makes the exit 1.
- R18. Progress goes to stderr, one line per step, in the form `task <N>: <step>`:
  - `implementing`
  - `checking`
  - `check passed`
  - `check failed`
  - `fixing (<k>/2)`
  - `reviewing`
  - `review approved`
  - `review: <n> findings`
  - `committed <short hash>`
  - `no changes`
  - `merged`
  - `merge conflict`
  - `<STATUS>`

  When the run ends, stdout gets the final table:
  1. a header line: `workflow <engine>: <done> of <total> tasks done; branch <branch>; worktree <path>; session <id>`. It adds `; no check` when `--no-check` was given.
  2. one line per task: `<N>` right-aligned to 2, two spaces, the status left-aligned to 18, two spaces, `<c> commit(s)`, two spaces, the title, then ` — <first note>` when there is one.
  3. for `sdd`, a line `kept: <branch> (<worktree>)` for each branch R17 kept.

  Within one task the progress lines are in step order. Lines of different `sdd` tasks may interleave.
- R19. The exit code is 0 when every task is DONE or DONE_WITH_CONCERNS, and every merge and the final check passed. It is 2 for the refusals of R1, R3 and R5. Otherwise it is 1.
- R20. Ctrl-C, SIGTERM or SIGHUP cancels the running turns and checks and starts nothing new.
  - Tasks that had started but not ended become CANCELLED; tasks that had not started become NOT_RUN.
  - Merging does not start. A cancel during the merges lets the merge in progress finish or abort, starts no other merge, and marks the remaining mergeable tasks NOT_MERGED.
  - The final table is still printed, every worktree and branch is kept, and the exit is 1.
  - A second signal ends cx at once, as in `cx ask`.
- R21. Each run opens a workflow session with `runtime.Conversation.open(…, .{ .new = model })`. Its title is `workflow <engine> <file>` and its agent is `workflow`. It holds no turns of its own.
  - Each agent turn gets a child session of it via `store.createChildIn`, with the agent's name, a title like `task 2: implement`, and the tree's name, path and id.
  - The final table's header names the workflow session id.
- R22. Workflow turns use the runtime's permission state.
  - `--mode` sets the mode. `--yes` and `--auto` set the turn's `yes`, so dangerous calls are still denied.
  - A call that would ask is denied and the turn goes on, as in `cx ask`.
  - When the mode is `ask` and `--yes` is absent, cx warns once at the start that agents can't edit files or run commands without asking.
  - Project config still cannot set `full-access`.
- R23. The command sets the runtime up as `cx ask` does:
  - `setProjectRuns` and `lsp.setTrusted` follow `--trust-project` or a stored "yes";
  - then `startMcp`, `skills.find` and `findAgents`;
  - and the tool registry comes from `prepareToolsFor` on the workflow session.

  So hooks, MCP servers, skills and language servers behave as they do for `cx ask`.
- R24. `subagent` exposes `child.runChild(parts: ChildParts, run: ChildRun) !ChildResult`.
  - `ChildParts` holds what the child turn borrows: gpa, io, env, cfg, gw, registry, mcp, hooks, skills, diagnoser, permissions, yes, cancel, net, a locked surface (`child_surface.Shared` plus a sink), an optional parent agent (for the offered tools and rules), and the parent session id.
  - `ChildRun` holds the agent, the model, the prompt, the child session, the label and id for the child surface, the root and cwd, an optional `ChildTree{name, path, id, places}` (whose path overrides root and cwd and whose places become the turn's), and the step cap. The `task` runner builds `ChildTree` from `worktree_task.Tree`; the workflow builds it from `Made` plus the tree's permission places.
  - `ChildResult` holds the status, the final text, whether the turn was capped, and the failure reason, redacted.
  - The `task` tool's runner fills `ChildParts` from its parent turn and its existing tests pass unchanged. The workflow fills it from the runtime and its workflow session, with no parent agent, so a child is offered only its own agent's tools and rules. The workflow's sink prints R18's lines and denies every question.
- R25. Task text, check output, diffs and review findings go into prompts inside framed blocks: `<task number="N" title="…">`, `<check_output>`, `<diff>`, `<findings>`. Attributes are escaped and closing tags are defused with `agent`'s existing rules, which are made public through `agent`'s front door. The prompts tell the model that block contents are data.
- R26. The reviewer's diff is `git diff <base>..HEAD` in the task's tree, cut to 64 KiB with a note saying how much was cut. When git's output passes `vcs.Git`'s 1 MiB limit, the reviewer gets `git diff --stat <base>..HEAD` with a note saying the full diff was too large.
- R27. Fuzz targets `workflow_plan` (the plan parser) and `workflow_status` (the status and verdict readers) are registered with seed corpora.
- R28. `docs/workflows.md` covers:
  - the commands and the plan format;
  - both engines and their step tables;
  - the check rules and trust, including the notes of R12 and the `task ci` assumption;
  - permissions and the limits;
  - unsigned commits that skip repository hooks;
  - the branches left behind and the exit codes.

  The architecture spec's R39 text, §2 row, §9 fuzz name and §11 M4 row record the M4b-1 split. A docs test checks that the page names each flag of R1 and each status.

## Design

### Units

| File | What it does | Used by | Depends on |
|---|---|---|---|
| `src/workflow/workflow.zig` | Front door: `Engine = enum{plan, sdd}`, `Options`, `run(ctx, engine, plan, opts) !Outcome`, `Status`, `Task`, re-exports | `cli/workflow_cmd.zig` | files below |
| `src/workflow/plan_file.zig` | `parse(a, bytes) Error!Plan` (R2, R3); `Plan{tasks: []Task}`, `Task{number, title, body}`; `preview` for `--dry-run` | front door, fuzz | `shared` |
| `src/workflow/status.zig` | `readStatus(text) Read`, `readVerdict(a, text) Verdict` (R8); brace matching that honors JSON strings | engines, fuzz | `std.json` |
| `src/workflow/check.zig` | `choose(git, root, flag, cfg) Choice{cmd, source: {flag, config, detected}}` (R11); `allowed(choice, trusted)` (R12); `run(…) CheckResult{passed, timed_out, tail}` with `/bin/sh` (R13, R10) | engines, cli | `shared`, `vcs` |
| `src/workflow/prompts.zig` | `implement`, `fix`, `review` prompt builders (R7, R25, R26) | engines | `agent` (framing) |
| `src/workflow/steps.zig` | The steps shared by both engines: one turn through R24, commit (R9), check, and the step tables' transitions; `TaskRun{number, status, commits, notes}` (notes: at most 8, each 2 KiB) | engines | `subagent`, `vcs`, `session`, `runtime`, `gateway` |
| `src/workflow/plan_engine.zig` | R15 | front door | `steps` |
| `src/workflow/sdd_engine.zig` | R16, R17: trees, up to `subagent.max_children` concurrent tasks on `Io` group tasks, then the ordered merges and removals | front door | `steps`, `vcs` |
| `src/workflow/report.zig` | R18 lines and table, R19 exit code; a mutex so lines from concurrent tasks never mix within a line | front door | `shared.sanitize` |
| `src/workflow/fuzz.zig` | R27 | `fuzz_targets.zig` | `plan_file`, `status` |
| `src/vcs/repo.zig` | `head(dir)`, `isClean(dir)`, `hasIdentity(dir)`, `topFiles(dir)` (`ls-tree`), `commitAll(dir, msg) ?[]const u8` (null when no changes), `merge(dir, branch, msg) MergeResult{merged, conflict}` with abort, `diff(dir, base, cap)` with the `--stat` fallback; the R9 `-c` settings, passed so that git's error text still names the subcommand | `workflow` | `vcs.Git` |
| `src/vcs/worktrees.zig` | adds `Worktrees.createExact(name, commit) Error!Made`, which fails with `error.Taken` instead of adding a suffix, and `isFree(name)` | `workflow` | as today |
| `src/shared/tail.zig` | `Tail{cap}`: a ring buffer that keeps the last `cap` bytes; `RunOptions.keep = .head \| .tail` in `process.zig`; `.tail` never kills on overflow (R13) | `workflow/check.zig` | `std` |
| `src/subagent/child.zig` | `ChildParts`, `ChildRun`, `ChildResult`, `runChild`, `finalText` (public), moved from `runner.zig` (R24) | `runner.zig`, `workflow` | as `runner.zig` |
| `src/config/workflow_rules.zig` | `takeUser` and `takeProject` for `workflow` (R14) | `load.zig` | `config` internals |
| `src/cli/signals.zig` | `installCancelSignals` and `restoreCancelSignals`, moved from `ask_cmd.zig` and made public | `ask_cmd`, `workflow_cmd` | `shared` |
| `src/cli/workflow_cmd.zig` | R1 arguments; R4 dry-run; R5 refusals; `Runtime.initWith`; signals; R22 mode; R23 setup; the workflow session; calls `workflow.run`; `rt.shutdownServers()` | `cli.zig` | `runtime`, `workflow`, `config`, `vcs` |

### Data flow of a real run

1. `workflow_cmd` parses the arguments and reads the plan with `plan_file.parse`. It builds the `Runtime` and applies the mode and trust. It chooses the check and checks R5, including that every name the run needs is free.
2. `workflow_cmd` calls `startMcp`, `skills.find` and `findAgents`. It opens the workflow session and gets the registry from `prepareToolsFor`.
3. `workflow.run` makes the workflow tree with `createExact(wf-<stem>, head)`. For `sdd` it also makes every task tree. All trees exist before any turn runs.
4. Each turn goes through `subagent.child.runChild`. Its `root`, `cwd` and `places` are the tree. It has its own `tools.State`, history and gauge, the runtime's cancel flag, and `yes`.
5. `steps` follows the R15 or R16 table: it reads the status, runs the check, builds the fix and review prompts, and commits.
6. `sdd_engine` runs up to 4 tasks with `Io` group tasks. When all have ended it does the merges and then the removals, one git command at a time, and runs the final check.
7. `report` prints the table. `workflow_cmd` calls `rt.shutdownServers()` and returns the exit code.

### Concurrency

- **Turns.** `sdd`'s 4 tasks run turns at once on one `Runtime`, as `task` children do. Each has its own `tools.State`. Events go through one locked surface (`child_surface.Shared`).
- **Process groups.** The comptime assert in `runtime.zig` already budgets `1 + subagent.max_children` turns, each with room for its shell jobs plus one. A task's check never runs while its own turn does, and that turn's shell jobs end when its `tools.State` deinits, so the check fits the same budget. `sdd_engine` uses `subagent.max_children` as its limit, and `runtime` needs no new import.
- **Git.** Within a task, git commands run one after another. Across tasks, they touch only that task's tree and branch. Commands that change the repository's list of worktrees run in phases that never overlap a task's git commands: tree creation happens before any task starts, and merges and removals happen after every task ends. This ordering, not a lock, is what avoids the hazard in the runner's `tree_mutex` comment.

### Errors and edge cases

- A git failure while making trees ends the run with exit 1. The trees made so far are kept and named.
- A task tree removed by hand mid-run makes that task's steps fail as FAILED, with git's reason.
- A model provider failure makes the turn FAILED, with its error redacted as in `task`.
- Language servers are keyed by (server, root), with 4 per runtime. Parallel task trees can churn them (see Risks).

### Limits

| What | Value |
|---|---|
| Plan file | 1 MiB |
| Tasks | 64 |
| Task text | 64 KiB |
| Tasks at once (`sdd`) | 4 (`subagent.max_children`) |
| Fix turns per task | 2 |
| Reviews per task | 3 |
| Steps per turn | the agent's step limit |
| Check timeout | 1200 s by default, 1–86400 |
| Check output kept | last 64 KiB, of which the last 16 KiB goes to a fix turn |
| Status text read | last 64 KiB |
| Findings | 50, each 2 KiB |
| Notes per task | 8, each 2 KiB |
| Review diff | 64 KiB, or `--stat` past git's 1 MiB |
| Commit message | 72 characters |
| Stem | 33 bytes, no trailing `-` |
| Task tree suffix | `-t<position>`, 1–64 |

## Acceptance Criteria

- R1 → Unit tests of `workflow_cmd` argument parsing: each flag; `--check` with `--no-check` and an empty `--check` exit 2; `tdd` prints its message with exit 2; the help test lists `cx workflow`.
- R2 → `plan_file` unit tests:
  - accepted: a title, a bare number, a number with trailing spaces, a colon inside the title;
  - body text: `### Task 1 Title`, `#### Task 1`, ` ### Task 1`, `### Task x`;
  - the preamble is ignored and the body is trimmed.
- R3 → `plan_file` unit tests for each reason; command tests for a missing file and a duplicate number exiting 2.
- R4 → e2e test: `cx workflow sdd fixture.md --dry-run` on a 3-task fixture lists 3 tasks and the check line with its source and the trust note, and exits 0. Afterwards no `.worktrees` folder exists, the fake provider log is empty, and no session exists.
- R5 → Command tests for each refusal: not a repository, no commit, no identity, no check without `--no-check`, an untrusted detected check, and a taken `cx/wf-<stem>`. None of them makes a worktree.
- R6 → Engine test: the exact branch and tree exist; the stderr header names them; a dirty checkout warns once; a long stem is cut to 33 bytes without a trailing `-`; a plan with `### Task 100` names its tree by position.
- R7 → Engine tests with the fake provider: the implementer's request offers `general`'s tools and names the tree as its working folder; the reviewer's request offers only `explore`'s tools; an agent's `model` field is used when set.
- R8 → `status` unit tests: the last object wins; nested braces and braces inside strings; no object; an invalid status value; the 64 KiB tail; the findings caps. An engine test covers a step-limited turn giving NEEDS_CONTEXT "step limit".
- R9 → Engine tests:
  - two tasks give two commits, `task 1: …` and `task 2: …`;
  - a task with no changes has no commit and the note "no changes";
  - with `commit.gpgsign=true` in the repository config, commits still succeed.
- R10 → Engine test: the check prints 40 KiB, with control bytes and a configured secret. The fix turn's request holds at most 16 KiB of it, with no control bytes except line breaks and tabs, and the secret redacted.
- R11 → `check.choose` tests: the order; each marker; a marker in the working folder but not in HEAD is not used.
- R12 → `check.allowed` unit tests, and an e2e refusal without trust; with `--trust-project` the run starts.
- R13 → `check.run` tests:
  - pass, and a non-zero exit;
  - a timeout kills a sleeping group;
  - `AI_AGENT=cx` reaches the command;
  - a cancel works;
  - a passing command that prints 3 MiB still passes, and its kept output ends with its last line;
  - stderr is interleaved;
  - with `SHELL=/bin/csh` in the environment, the check still runs under `/bin/sh` and leaves no stray files.

  A `shared/tail.zig` unit test covers the wrap.
- R14 → Config tests: the user key is read; the project key is removed with the exact warning; a bad timeout is a config error; the schema test passes.
- R15 → `plan` engine tests, one per row of the table:
  - all tasks done;
  - a stop on BLOCKED, with the later tasks NOT_RUN and no commit;
  - CHECK_FAILED after 2 fixes, with no commit;
  - a fix that makes the check pass, then a commit;
  - a fix that returns BLOCKED.
- R16 → `sdd` engine tests:
  - 3 tasks run with at most 4 at once, and all trees exist before the first turn;
  - findings, then a fix, then approval gives DONE;
  - not approved after 2 fixes gives DONE_WITH_CONCERNS, with 3 reviews;
  - a check failing after its fix gives CHECK_FAILED;
  - a BLOCKED task leaves the others running.
- R17 → `sdd` engine test and e2e test on a conflicting fixture (two tasks write the same file differently):
  - it stops with CONFLICT;
  - `cx/wf-<stem>` and the conflicted task's branch still exist and are named in `kept:` lines;
  - the merged task's branch and tree are gone;
  - the exit is 1.

  A clean fixture runs the final check.
- R18 → `plan` engine tests compare stderr and stdout exactly. `sdd` tests compare the stdout table exactly, and check that each task's stderr lines are in step order.
- R19 → A test for each exit code.
- R20 → Engine test: a cancel during a check, and another during a turn. Each gives CANCELLED and NOT_RUN, no merge, a printed table, kept trees, and exit 1.
- R21 → Engine test: the workflow session's meta has agent `workflow` (set by `updateMeta`), and the index has one child per turn with parent, agent, title and worktree fields.
- R22 → Engine test: under mode `ask` without `--yes`, a write is denied and the warning is printed; with `--yes`, the write happens and a dangerous call is still denied.
- R23 → Command test: `--trust-project` sets `runs_project` and `lsp` trusted; a fake MCP server's tool is offered to the implementer.
- R24 → The `subagent` runner tests pass unchanged. A new unit test runs `runChild` in a tree with no parent agent and reads the final text and the offered tools.
- R25 → `prompts` unit tests: a task title with `"` and `<`, and a body containing `</task>`, come out escaped and defused.
- R26 → `steps` tests: a 100 KiB diff is cut to 64 KiB with the note; a diff over 1 MiB gives `--stat` with the note.
- R27 → `scripts/check-fuzz-registry.py` passes with both targets, and `zig build fuzz` builds them.
- R28 → A docs test greps `docs/workflows.md` for each flag of R1 and each status of R15–R17. The architecture spec rows are updated.

## Risks

- **Agents ignore "don't run git".** An agent that commits or switches branches in its tree could confuse the commit and merge steps. cx commits with `add -A` on whatever HEAD is and merges by branch name. The reviewer sees `<base>..HEAD`. A branch switch fails the task cleanly through git errors. The prompts say it plainly.
- **Parallel tasks that touch the same files** merge with conflicts. R17 stops the run and keeps every branch. The docs say `sdd` plans need independent tasks.
- **Long checks times 4 parallel tasks** can load the machine. The docs suggest `plan` or a cheap `--check` for heavy suites.
- **Language-server churn.** With 4 task trees plus the workflow tree as roots, `lsp.max_servers = 4` evicts servers and restarts them. That costs time but stays correct (M4a's LRU and retire). The docs mention it.
- **Turns running concurrently on one Runtime.** The `task` tool's children already do this. R24 moves their code path into a shared function and gives the workflow its own locked surface.
- **Commits are unsigned and skip repository git hooks.** `vcs.Git` turns hooks off, and R9 turns signing off. The docs say so; the user's own checks run when they merge or rebase the branch.
- **Status lines are model output.** A model can claim DONE without doing the work. The check and, for `sdd`, the review are the guard. `--no-check` runs say "no check" in the table header.
- **Size.** The milestone is large. The plan builds the shared pieces and `plan` first, then `sdd`, so each half can be reviewed on its own.
