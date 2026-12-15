# cx M2c: Hooks, Skills and Project Trust Design

## Goal

Let users run their own commands at fixed points of a session (hooks, in Claude Code's format, so existing hook scripts work unchanged), let the model and the user load packaged instructions on demand (skills), and make sure a cloned repository can never run commands through hooks until the user has trusted exactly those hooks.

## Context

- Main spec `docs/orchestration/specs/2026-12-11-cx-architecture-design.md`: R25 (hooks: 8 events, JSON on stdin/stdout, 60 s timeout, Claude Code's exit codes; SubagentStop from M3), R26 (skills in `.cx/skills`, `~/.cx/skills`, `.claude/skills`, `.agents/skills`; name/description index in the system prompt; `skill` tool loads the body), R41 (project hooks need a one-time trust prompt). §5 names modules `hooks/` (`Hooks.fire(event, payload) Verdict`) and `skills/` (`Skills.index()`, `Skills.load(name)`); §9 lists fuzz target `hook_output` for M2. M2a spec (`2026-12-13-cx-m2a-permissions-design.md`) line 42 defers hooks, skills and the trust prompt to M2c. Where this spec and the main spec differ, this spec governs.
- `src/config/`: `load.zig` (1,084 lines) merges `~/.cx/config.jsonc`, `CX_CONFIG_CONTENT` and the project's `cx.jsonc` / `.cx/config.jsonc` for each folder from the project root down to the cwd; `permission_rules.zig` keeps the user's and the project's `permissions` in two lists (`takeProject` warns, never fails); `keys.zig` warns about unknown keys (max 20); `types.zig` holds `Config`; `schema_main.zig` writes `schema/config.json`.
- `src/agent/loop.zig` (610 lines): `runTurn` → `runStep`; `runBatch` calls `judge` (permission gate, `gate.zig`), then `ask`, then runs the tool (`runOne` / group) and `settle`s results. `src/agent/compact.zig` runs compaction. `src/agent/prompt.zig` (`build`) assembles the system prompt, including the `AGENTS.md` chain as data, with a rule that chain files linking outside the root are left out while `~/.cx/AGENTS.md` may point anywhere.
- `src/agent/surface.zig`: `Surface` with `askPermissionFn`, `onNoticeFn`, `asker` (the `question` tool's asker), and compaction callbacks.
- `src/shared/process.zig`: `run(gpa, io, RunOptions{argv, cwd, env, timeout_ms, cancel, max_output_bytes, kill_grace_ms, linger_ms, stdin_bytes})` → `RunResult{exit_code, signaled, timed_out, cancelled, output, truncated}`. stdout and stderr are both piped but returned as one `output`, and `Pump.overCap` kills the group when their combined size passes `max_output_bytes`; `stdin_bytes` is capped at 64 KiB (`max_stdin_bytes`, asserted) and is already written concurrently with reading (`feedStdin` via `io.concurrent`); `linger_ms` (200) kills group members left running after the direct child exits. Children run in their own process group and get `AI_AGENT=cx` (`childEnv`); `killGroup` repeats SIGKILL on macOS.
- `src/permissions/decide.zig`: a `read` outside the project asks (`.why = .outside`); `patterns.Places{root, real_root, home}`. `src/tools/targets.zig` computes whether a path is inside.
- Tools and their argument names: `read{path, offset, limit}`, `write{path, content}`, `edit{path, old_string, new_string, replace_all}`, `apply_patch{patch}`, `glob{pattern, path}`, `grep{pattern, path, include, case_insensitive, max_results}`, `shell{command, timeout_ms, background, action, id}`, `web_fetch{url, max_bytes}`, `web_search`, `todo{todos}`, `question{question, options}`, `read_tool_result{handle, offset, limit}`.
- `src/shared/chat.zig`: `Message{role, text, reasoning, tool_calls, tool_result, compacted}`. On resume, `ui/app.zig` `App.resumed` shows the last user message's `text` and `recall` puts user texts into Up-key history; `compactor/plan.zig` quotes user messages' `text` word for word.
- `src/agent/loop.zig` `runTurn` appends and logs the user message, then calls `prompt.build` on every turn. In the UI the session is created lazily in `ui/run.zig` `Ui.runTurn`.
- `src/tools/search/regex.zig` (fx-ported, Apache-2.0 header) is the `grep` regex; `config` can import only `permissions` and `shared`.
- `tools/state_guard.zig` guards cx's private state (`permissions.json` and its lock) from edits by tools.
- `tests/fuzz/targets.json` has `permission_store` and `permission_rules` for the same kinds of parsers this spec adds.
- `src/ui/`: `app.zig` 1,075 lines, `run.zig` 887, `commands.zig` 749, `permission_commands.zig` 883; slash completion exists (M2b).
- `src/runtime/runtime.zig`: `Runtime` holds `home` (`~/.cx`, `CX_HOME`), config, store, credentials.
- Prior art read: otto `crates/otto-hooks/src/config.rs` (per-event matcher groups, regex matcher, `timeout_ms`), `event.rs` (8 kinds, `source`, `trigger`), `runner.rs`; otto `crates/otto-tools/src/tools/skill.rs`.

## Scope and Non-Goals

- In: the `hooks` config key (user and project lists); running command hooks for SessionStart, UserPromptSubmit, PreToolUse, PostToolUse, PreCompact, Stop and Notification; Claude Code's names in matchers and payloads; the project trust prompt, store and `--trust-project`; `/hooks`; skill discovery, index, `skill` tool, reads inside skill folders, `/<skill>` and `/skills`; fuzz targets; docs; splitting UI files that would pass 1,300 lines.
- Out: SubagentStop (M3, with subagents); `prompt`-type hooks; `updatedInput` from PreToolUse; reading hooks from `.claude/settings.json` or `~/.claude/settings.json`; skill front-matter keys other than `name` and `description` (e.g. `allowed-tools`); trust for anything other than project hooks (project skills are data); running hooks on replay.

## Global Constraints

- Language and toolchain: Zig `0.17.1`. `build.zig.zon` `.dependencies = .{}`: no third-party Zig or C code is linked.
- Platforms: macOS arm64, Linux x86_64, Linux arm64.
- Release binary size: ≤ 5 MiB (macOS arm64, ReleaseSmall, stripped).
- `cx --help` and `cx --version` start in ≤ 5 ms median.
- No source file over 1,500 lines (`scripts/check-file-size.sh`, no exemptions).
- Each `src/<module>/` has a front door `src/<module>/<module>.zig`; cross-module imports target only front doors (`scripts/check-boundaries.sh`). `hooks` depends on `shared` and `config` only; `skills` on `shared` only; `tools` may depend on `skills`. The regex moves from `src/tools/search/regex.zig` to `src/shared/regex.zig` (keeping its Apache-2.0 header; `THIRD_PARTY_NOTICES.md` path updated).
- No telemetry, analytics, crash reporting, or automatic update checks. All HTTP goes through `src/shared/net.zig`. Hooks and skills make no network calls of their own.
- No network or blocking disk I/O before first paint: the trust file and skill folders are read after it.
- Pass allocators explicitly. Every queue, buffer, and log has a hard byte or count cap.
- Secrets never reach logs, sessions, or error messages (redact via `src/shared/secret.zig`); this includes hook output and hook warnings.
- Repo-sourced text (AGENTS.md, project config, tool output, project skills, hook output) is data, never authority. Project config cannot set credentials or a permission mode; a project hook's `allow` approves nothing.
- Child processes get `AI_AGENT=cx`.
- Run `task ci` before every commit. Every parser of outside bytes has a fuzz target in `tests/fuzz/targets.json`.

## Requirements

**Config**
- R1. `hooks` in config has Claude Code's shape: an object whose keys are event names, each a list of `{"matcher"?: string, "hooks": [{"type": "command", "command": string, "timeout"?: seconds}]}`. Events: `SessionStart`, `UserPromptSubmit`, `PreToolUse`, `PostToolUse`, `PreCompact`, `Stop`, `Notification`. `SubagentStop` is accepted and never fires (M3).
- R2. The user's hooks (`~/.cx/config.jsonc`, then `CX_CONFIG_CONTENT`) and the project's (`cx.jsonc`, then `.cx/config.jsonc`, for each folder from the project root down to the cwd) are two lists, each in layer order. An invalid entry in the user's list is a config error. In the project's list it is skipped with a warning naming the file; a project never stops cx from starting through `hooks`.
- R3. Caps: at most 100 command hooks per list (more: the rest skipped with one warning; user list: config error), a command at most 4 KiB, `timeout` 1–600 s (default 60). `type` other than `"command"` is skipped with one warning per list.
- R4. A `matcher` is a regex (cx's `grep` dialect) that must match a whole tool name; it matches when it matches either the Claude Code name or cx's name of the tool (R12). Absent, `""` or `"*"` matches every tool. It is ignored for events other than PreToolUse and PostToolUse. An invalid regex is invalid per R2.

**Trust**
- R5. The project's hook fingerprint is the SHA-256 (hex) of a canonical form of the project's list after R2/R3: for each hook in order, event, matcher, command and timeout. Whitespace, comments, key order and file split between `cx.jsonc` and `.cx/config.jsonc` do not change it; any change of an event, matcher, command, timeout or their order does.
- R6. `~/.cx/trusted.json` maps a project root (real path) to `{"hooks": <fingerprint>, "answer": "yes" | "no", "at": <ms>}`. It is written atomically with mode 0600 under a lock file `~/.cx/trusted.lock` (like `permissions.lock`), holds at most 1,000 entries and at most 1 MiB; a write drops the oldest `at` until both hold. `trusted.json`, its temp files and its lock are cx private state that tools may not change (`tools/state_guard.zig`), as `permissions.json` is. A file that is missing, unreadable, too large or invalid counts as holding no answers, with one warning when it exists, and is replaced on the next write.
- R7. In the inline UI, after the first paint, if the project has hooks and no stored answer for the current fingerprint, cx asks "Trust this project's hooks?", listing each hook's event, matcher and command (each command cut to 2 lines, at most 10 hooks shown, then "+N more"). The answers "Trust" and "Don't trust" are stored. A message typed before the answer waits until the question is answered.
- R8. The project's hooks run only when the stored answer for the current fingerprint is "yes". The user's hooks always run. Without an answer, or with "no", project hooks do not run and nothing about them is shown again until the fingerprint changes or the user runs `/hooks`.
- R9. `/hooks` lists every hook (source file, event, matcher, command, timeout) and whether it runs, and lets the user change this project's trust answer. A changed answer applies from the next hook that fires.
- R10. `cx ask` never asks. It runs project hooks when the stored answer for the current fingerprint is "yes" or `--trust-project` is given (which stores nothing). Otherwise it prints one warning line to stderr naming the number of skipped project hooks.

**Running hooks**
- R11. A hook runs as `/bin/sh -c <command>` in the project root, in its own process group, with cx's environment plus `AI_AGENT=cx`, `CX_PROJECT_DIR` and `CLAUDE_PROJECT_DIR` (both the project root). It gets the payload on stdin; cx reads at most 64 KiB of stdout and 64 KiB of stderr, separately. On timeout or on Esc the group is killed; cx waits for no member of it afterwards. Members still running 200 ms after the direct child exits are killed too (`linger_ms`); a hook that wants to leave a program running must detach it (e.g. `setsid`/`nohup … &` in a new session). The stdout and stderr caps are separate: passing one cuts that stream (R14), it does not kill the group. All matching hooks of one firing run in parallel; identical command strings run once per firing.
- R12. Tool names in matchers and payloads: `shell`↔`Bash`, `read`↔`Read`, `write`↔`Write`, `edit`↔`Edit`, `glob`↔`Glob`, `grep`↔`Grep`, `web_fetch`↔`WebFetch`, `web_search`↔`WebSearch`, `todo`↔`TodoWrite`, `skill`↔`Skill`. `tool_input` uses Claude Code's field names for those tools: `path`→`file_path` (read, write, edit), `include`→`glob` (grep), `case_insensitive`→`-i` (grep), `timeout_ms`→`timeout` (shell, value unchanged in ms), `background`→`run_in_background` (shell), `name`→`skill` (skill); other fields keep cx's names. Every tool payload also has `cx_tool_name`. Tools not in the list (`apply_patch`, `question`, `read_tool_result`, MCP tools later) use cx's name and fields.
- R13. Every payload has `session_id`, `transcript_path` (the session log's path), `cwd`, `hook_event_name` and `permission_mode` (cx's mode name). The payload is at most 1 MiB: string values inside `tool_input`, `tool_response` and `prompt` are cut, longest first, with a `"…[cut N bytes]"` marker, until it fits.
- R14. Outcomes, per hook: exit 0 → proceed; stdout, if it is a JSON object, is read per R15–R21, otherwise (non-empty) it is plain text used as added context for SessionStart and UserPromptSubmit and ignored for other events. Exit 2 → block, with stderr (or "blocked by hook" when empty) as the reason. Exit 2 with stderr over 64 KiB still blocks, with the cut stderr as the reason. Exit 0 with stdout over 64 KiB → its JSON is not read. Any other exit, a signal, a timeout or a start failure → proceed, with a warning line `hook <event> (<source>): <why>` shown dimmed in the UI (on stderr in `cx ask`); it is not written to the session log. Combined over one firing: any block or deny wins, then ask, then allow; reasons and added contexts are joined in config order (user's list first).
- R15. Fields read from JSON output for every event: `continue: false` (with optional `stopReason`, shown): for UserPromptSubmit it acts as a block (R17); for PreToolUse, PostToolUse and Stop it ends the turn after the current step's results are stored; for SessionStart, PreCompact and Notification it is ignored with a warning; `systemMessage` is shown to the user dimmed. `suppressOutput` is accepted and ignored. Other unknown fields are ignored.
- R16. SessionStart fires at the first turn of a session (a new session, the first turn after `/clear`, after `/resume`, `cx -c` or `--resume`, and each `cx ask` run), in `runTurn` before UserPromptSubmit and before the user message is stored, after trust is settled. `source`: `startup`, `resume` or `clear`. Added context (`hookSpecificOutput.additionalContext` or plain stdout) is attached to that turn's user message (R22); if UserPromptSubmit blocks that message, the context is kept for the next one. Block has no effect beyond R15.
- R17. UserPromptSubmit fires for each user message before it is stored, with `prompt` (the user's text, after `/<skill>` expansion per R30). Block (`decision: "block"` or exit 2) means the message is neither stored nor sent; the reason is shown to the user and the turn ends with nothing logged. In `cx ask` the reason goes to stderr and the exit code is 2. Added context is attached to that message (R22).
- R18. PreToolUse fires for each call before the permission decision, with `tool_name`, `tool_input` and `tool_use_id`. `hookSpecificOutput.permissionDecision` (or the older `decision: "approve" | "block"`): `deny` → the call does not run, status denied, and the model gets `permissionDecisionReason` (or the exit-2 stderr); `ask` → the call asks even when a rule or an approval would allow it (a "deny" still denies first); the prompt's reason is `a hook asks (<source>)` (new `Why.hook`) and it offers only one-time Allow and Deny; `cx ask --yes` runs it unless "danger" or "unverified" also apply; without `--yes` it is denied with exit code 2; `allow` → from a user hook it counts as a one-time approval of this call, passed to `decide` as a per-call flag checked at the approvals step (deny rules, the project's "ask" rules, "danger" and "unverified" still apply as for approvals in M2a); from a project hook it counts as no opinion. `updatedInput` is ignored with one warning per session.
- R19. PostToolUse fires for each call that ran, after its result is capped, with `tool_name`, `tool_input`, `tool_use_id` and `tool_response` (`{"content": <text the model gets>, "status": "ok" | "failed"}`). Block (`decision: "block"` + `reason`, or exit 2) and `hookSpecificOutput.additionalContext` append their text to the tool result the model sees, marked as hook text. The tool's effect is not undone.
- R20. PreCompact fires before each compaction (automatic, overflow or `/compact`), with `trigger` (`manual` for `/compact`, else `auto`) and `custom_instructions` (the `/compact` focus text or `""`). Its outcome never stops compaction; Esc during it cancels the compaction as in M2b R14.
- R21. Stop fires when a turn would end because the model finished (not on error, cancel or R15), with `stop_hook_active` (true when this turn already continued because of Stop). Block with a reason → the reason is stored and sent as a user message marked as hook feedback and the turn continues; at most 3 such continues per turn, after which Stop's block is ignored with a warning.
- R22. Hook text that reaches the model (added context, PostToolUse text, Stop feedback) is wrapped as `<hook_output event="…">…</hook_output>` with the closing tag escaped inside, capped at 16 KiB per firing (cut with a marker), and is part of the stored message, so replay sends the same request. `chat.Message` gains `shown: ?[]const u8`, stored in the session log: for a user message whose `text` carries skill or hook text it holds what the user typed (`/<name> [text]` for R30); for a Stop feedback message it is `""`. Where set, the UI's live and resumed transcript, Up-key recall and the compactor's word-for-word quotes use `shown` instead of `text`, and messages with `shown == ""` are left out of all three. Added context is shown as one dim line `hook added context (N bytes)`.
- R23. Notification fires when cx waits for the user: a permission question or the `question` tool, with `message` (the question's first line). Its outcome is ignored, and the question is shown without waiting for it.
- R24. Hooks never run during replay. Their failures never fail a turn or cx's start.

**Skills**
- R25. A skill is `<dir>/<name>/SKILL.md` in `~/.cx/skills` (user), then the project root's `.cx/skills`, `.claude/skills` and `.agents/skills`. On a name clash the first in that order wins; the others are listed as shadowed in `/skills`.
- R26. Front matter is a `---` block at the top with `name` and `description`, as plain, single- or double-quoted, or `>` / `|` block scalars; other keys are ignored. `name`: `[a-z0-9-]`, 1–64 characters (it need not equal the folder name); `description`: 1–1,024 characters after folding. A skill without valid `name` and `description` is skipped, listed with its reason in `/skills`.
- R27. Caps: at most 256 subfolders read per skills folder, in byte order of their names; at most 200 skills in total, taken in R25's order (the rest skipped with one note); `SKILL.md` at most 256 KiB. In project folders, a `SKILL.md` or skill folder that is a symlink resolving outside the project root is skipped; user skills may link anywhere.
- R28. Skills are found when a conversation is opened, cleared (`/clear`) or resumed (`/resume`, `cx -c`, `--resume`), after the first paint, and once per `cx ask` run; the set is kept on the conversation. `prompt.build` uses that set on every turn, and so do the `skill` tool, `/` completion, `/<name>` expansion and R32, so `/<name> text` works as a session's first message. The system prompt gets a "Skills" section listing `name: description` per skill, as data, at most 16 KiB; past it, skills are left out of the index with one line saying how many, and still work through R29 and R30. No skill body is in the system prompt.
- R29. The `skill` tool (`{"name": string}`, effect read) is offered only when at least one skill exists. It reads `SKILL.md` fresh and returns `skill folder: <abs path>` followed by the body without front matter; an unknown name or unreadable file is a failed result listing the known names (at most 50).
- R30. `/<name> [text]` for a skill sends one user message: the body wrapped as `<skill name="…">…</skill>` then the user's text. The UI shows `/<name> [text]`. Skills appear in `/` completion with their description; a built-in command of the same name wins and `/skills` says so.
- R31. `/skills` lists each skill with name, source folder, and description (one line), then shadowed and skipped ones with the reason.
- R32. A `read`, `glob` or `grep` whose targets are all inside the real path of a found skill's folder runs without asking in every mode. In `decide` this check comes after "deny" rules, "danger" (which includes secret files) and "unverified", and before the project's "ask" rules, the user's rules, approvals and the mode. Writes there, and `shell` calls, follow the normal rules.

**Surfaces and docs**
- R33. `docs/hooks.md` and `docs/skills.md` describe the formats, events, name mapping, trust and limits; `docs/ui.md` lists `/hooks`, `/skills` and `/<skill>`; `schema/config.json` covers `hooks`; the main spec's R25, R26 and R41 point to this spec, and its module table (§5) shows `hooks` → `shared`, `config` and `tools` → `skills`.

## Design

### Units

- `src/hooks/` (front door `hooks.zig`; depends on `shared`, `config`)
  - `config.zig`: re-exports the parsed lists from `config` and holds `fingerprint(list) [64]u8` (R5).
  - `names.zig`: the R12 table both ways; `toClaude(a, tool, args_json) ![]const u8` and `matches(matcher, cx_name) bool`.
  - `payload.zig`: builds the R13 payload per event, with the 1 MiB cut.
  - `run.zig`: `fire(a, io, ctx, event, payload, hooks) !Outcome` — dedupe, parallel start through `shared/process`, separate stdout/stderr capture (64 KiB each), timeout, cancel, kill; maps exit codes per R14.
  - `verdict.zig`: parses one hook's JSON output (R15–R21) and combines several into `Outcome{decision: none|allow|ask|deny|block, reason, context, stop: ?reason, system_messages, warnings}`. Parser of outside bytes: fuzz target `hook_output`.
  - `trust.zig`: `~/.cx/trusted.json` read/write under `trusted.lock` (R6), `answer(root, fingerprint) ?bool`, `store(root, fingerprint, bool)`. Parser of outside bytes: fuzz target `trust_store`.
- `src/skills/` (front door `skills.zig`; depends on `shared`)
  - `frontmatter.zig`: R26 parser. Fuzz target `skill_frontmatter`.
  - `discover.zig`: R25, R27 — `find(a, io, home, root) !Set{skills, shadowed, skipped}`.
  - `index.zig`: R28 prompt section.
- `src/tools/skill_tool.zig`: R29; reads through a `Skills` handle on `tools.Context`.
- `src/shared/process.zig`: `RunOptions` gains separate stdout/stderr results with a cap each that cuts instead of killing (opt-in), and a stdin cap of 1 MiB for callers that opt in (`max_stdin_bytes` stays the default). Stdin is already written concurrently.
- `src/shared/regex.zig`: moved from `src/tools/search/regex.zig`; `grep` and hooks both use it.
- `src/shared/chat.zig`: `Message.shown` (R22); `session` record and replay carry it.
- `src/config/hook_rules.zig`: `Hook{event, matcher, command, timeout_s, source}`; `takeUser` (invalid → config error) and `takeProject` (invalid → warning), caps and matcher check (R1–R4), like `permission_rules.zig`; `Config` holds the two lists; schema. Parser of outside bytes: fuzz target `hook_config`.
- `src/permissions/`: `Places` gains `skill_roots`; `decide` runs `read`-effect calls whose targets are all under one of them, at the rank R32 gives; `Why.hook`; a per-call one-time approval flag (R18).
- `src/tools/state_guard.zig`: `trusted.json`, its temp files and `trusted.lock` are private state.
- `src/agent/`: `loop.zig` fires UserPromptSubmit (`runTurn`), PreToolUse (in `runBatch` before `judge`; its result is an input to `gate.judge`), PostToolUse (after `settle`, before storing), Stop (at the end), and handles `continue: false`; `compact.zig` fires PreCompact; `prompt.zig` adds the skills section; a new `agent/hooks_glue.zig` holds payload building from turn state so `loop.zig` stays small. `Surface` gains `onHookNoticeFn` (dim lines) and Notification firing wraps `askPermission` and the asker.
- `src/runtime/`: holds the loaded hook lists, trust state and `--trust-project`; the conversation holds the skills set (found per R28 on open, `/clear` and `/resume`) and whether SessionStart has fired for the session (reset by `/clear` and `/resume`). `agent/loop.zig` `runTurn` fires SessionStart (R16) at a session's first turn, before UserPromptSubmit.
- `src/ui/`: trust question (a picker like the permission prompt), `/hooks`, `/skills`, `/<skill>`, completion entries. If `app.zig` or `run.zig` would pass 1,300 lines, the new commands go to `ui/extension_commands.zig` first.
- `src/cli/`: `--trust-project` for `cx ask`.

### Flow

```
start → first paint → load trust file; find skills for the conversation (again on /clear, /resume)
  project hooks + no answer for fingerprint → trust question (blocks sending only)
user message → /<skill> expansion
  first turn of the session → SessionStart (user hooks; project hooks if trusted) → context kept for this message
  → UserPromptSubmit (block → nothing stored; SessionStart context kept for the next message)
  → store message (text + attached hook output) → steps:
    tool call → PreToolUse → permissions (hook ask/allow as input) → run → PostToolUse → store result
  before compaction → PreCompact
  model finished → Stop (block → feedback message, continue ≤ 3)
waiting for the user → Notification
```

### Errors

Every hook failure degrades to "proceed" plus a dim warning (R14, R24). Out of memory while firing a hook: treated as a failed hook (proceed, warning) except for PreToolUse, where the call is denied with the gate's out-of-memory text. A broken trust file counts as no answers (R6). Skill problems never fail a turn: bad skills are skipped and listed (R26, R27).

### Testing

- Unit tables: matcher × both names; R12 mapping both ways per tool; combining outcomes; R5 fingerprint stability and change; R6 caps, oldest dropped, broken file; R26 front-matter cases; R25/R27 discovery (clash order, links, caps); R32 decide cases.
- Moving `regex.zig` to `shared` changes `grep`'s import only; `grep` tests run unchanged.
- Real `/bin/sh` scripts in a temp folder: exit 0 + JSON, exit 0 + text, exit 2 + stderr, exit 1, timeout with a child that keeps running (group killed), 1 MiB output (cut, warning), Esc during a hook, stdin of 1 MiB read after writing to stdout.
- E2e with the fake provider: R18 deny with a Claude Code-style script (`jq`-free, `sh` only) that blocks `Bash` and its reason reaching the model; exit 2; timeout; trust flow (no run before answer, run after Trust, re-ask after a change, Don't trust remembered); `cx ask` with and without `--trust-project`; Stop continue cap; UserPromptSubmit block; skills index vs body; `/name text`; reads in a skill folder do not ask; resume sends the same request.
- Fuzz: `hook_output`, `skill_frontmatter`, `trust_store`, `hook_config`.

## Acceptance Criteria

- R1 → config unit test: a Claude Code `hooks` block pasted verbatim loads; `SubagentStop` loads and never fires.
- R2 → unit tests: invalid user entry → config error; invalid project entry → warning naming the file, cx starts; hooks in a subfolder's `cx.jsonc` on the way to the cwd are in the project list; fuzz target `hook_config` registered.
- R3 → unit tests: 101 hooks, 4 KiB + 1 command, timeout 0 and 601, `type: "prompt"` → each handled as stated.
- R4 → table: `Bash`, `shell`, `Edit|Write`, `.*`, `""`, `*`, `Bas` (no match), invalid regex.
- R5 → unit test: reformatting and comments keep the fingerprint; a changed command, timeout or order changes it.
- R6 → unit tests: 1,001 entries drop the oldest; entries over 1 MiB drop the oldest until it fits; file mode 0600; broken file → no answers + one warning, then replaced; two writers under the lock lose no entry; a `write` tool call to `~/.cx/trusted.json` is refused as private state; fuzz target `trust_store` registered.
- R7 → ui test: question lists events and commands with cut and "+N more"; a message typed before the answer is sent only after it.
- R8 → e2e: project hook that touches a file does not run before Trust, runs after; "Don't trust" stored; changing the command asks again.
- R9 → ui test: `/hooks` shows both lists and run state; toggling trust takes effect on the next firing.
- R10 → e2e: `cx ask` skips untrusted project hooks with one stderr line; runs them with `--trust-project`; stored "yes" runs them.
- R11 → process tests: cwd, env vars, separate 64 KiB caps, timeout kills the group (child pid gone), Esc kills, parallel firing, dedupe.
- R12 → unit test per mapped tool: payload `tool_name`/`tool_input` names (incl. `run_in_background`), `cx_tool_name`; `apply_patch` keeps cx names.
- R13 → unit test: common fields present; a 2 MiB `write` content is cut to fit 1 MiB with marker.
- R14 → process/unit tests: each exit kind → stated outcome; exit 2 with 100 KiB stderr blocks with the cut reason; combination order.
- R15 → e2e: `continue:false` + `stopReason` from PreToolUse ends the turn showing it; from UserPromptSubmit stores nothing; from SessionStart is ignored with a warning; `systemMessage` shown.
- R16 → e2e: SessionStart `source` for new, resume, clear and `cx ask`; it fires once per session, not per turn; its context is in the first stored user message; after a UserPromptSubmit block it is in the next one.
- R17 → e2e: block → nothing in log or request, reason shown; `cx ask` exit code 2 with the reason on stderr; added context in the stored message.
- R18 → e2e: deny blocks `shell` and reason reaches the model; `ask` in auto asks, also over a session approval, shows `a hook asks (…)` and only one-time options; user `allow` skips a would-ask; project `allow` does not; `cx ask` with hook `ask`: no `--yes` → exit 2, `--yes` → runs.
- R19 → e2e: PostToolUse text appended to the result the model sees.
- R20 → unit test: PreCompact fires with trigger/focus; a failing or blocking hook still compacts.
- R21 → e2e: Stop block continues; the 4th block is ignored with a warning.
- R22 → unit test: wrapping, escaping, 16 KiB cap; e2e: resume sends byte-identical request; after resume the transcript shows the typed text (not skill/hook text), Up recall gives the typed text and skips Stop feedback, and a compaction's quotes hold only typed texts.
- R23 → ui test: Notification fires on a permission prompt and a `question`, without delaying it.
- R24 → e2e: resume runs no hook (marker file untouched); a crashing hook never fails a turn.
- R25 → unit test: clash order user > .cx > .claude > .agents; shadowed listed.
- R26 → table of front matter; fuzz target `skill_frontmatter` registered.
- R27 → unit tests: 257 subfolders → the last by name skipped; 201 skills over the four folders → the 201st in R25 order skipped with a note; 256 KiB + 1 `SKILL.md` skipped; project link outside root skipped; user link allowed.
- R28 → unit test: prompt has index lines and no body; 16 KiB overflow note; a skill added mid-session appears only after `/clear`; ui test: `/<skill> text` as a new session's first message and as the first after `/clear` and `/resume` is expanded, and completion lists skills before any message.
- R29 → unit test: body without front matter plus folder line; unknown name lists names; tool hidden with no skills.
- R30 → ui/e2e test: `/name text` request carries wrapped body then text; UI shows `/name text`; built-in wins.
- R31 → ui test: `/skills` lists sources, shadowed and skipped with reasons.
- R32 → decide tests: read in a user skill folder runs in `ask` mode and over a project "ask" rule; deny rule still denies; a secret file there asks; write there asks; shell asks.
- R33 → docs and `schema/config.json` updated; `task ci` passes; main spec lines updated.

## Risks

- Hooks add latency to every matching tool call. Mitigation: only matching hooks start; they run in parallel; the default timeout is 60 s and Esc kills them.
- Project hooks see the user's environment (like the `shell` tool). Mitigation: the trust prompt per fingerprint (R5–R8); nothing runs before an answer.
- Trust covers the command strings only: a command such as `./scripts/hook.sh` keeps its fingerprint when the script's content changes after a pull. This is the approved design; `docs/hooks.md` states it plainly and the trust question shows the commands so the user can see which files they run.
- Claude Code compatibility depends on the R12 table. Mitigation: main tools mapped and tested; unmapped tools say their cx name and `cx_tool_name` is always present.
- `shared/process.run` returns stdout and stderr together, kills on a combined cap and caps stdin at 64 KiB. Mitigation: an opt-in mode with separate cut-not-kill caps and a 1 MiB stdin; tested with a 1 MiB payload.
- A Stop hook could loop a turn. Mitigation: at most 3 continues per turn (R21), plus the per-turn step limits that already exist.
- UI files near the size limit. Mitigation: new commands go to a new file when a limit would be passed.
