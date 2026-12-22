# Live Area and Tool Summaries Design

## Goal

Make a running turn in the terminal UI easier to follow: one status row with the whole turn's time and tokens, running tools shown with their full command or path, a short count on each finished tool's card (`+42 −7`, `120 lines`, `exit 0`), and one line that sums up a turn that ran tools.

## Context

- `src/ui/app.zig` (1,339 lines) builds the live region in `App.frame`: the streamed reply, one row per running tool (`app.tools`, each `Running{ id, label, since }`, label `"<name>  <arg>"`), and a status row (`progress(...)`: `• <label>  <n> s`) that shows only when no tool runs. `app.since` restarts each time `working(...)` changes `app.doing` (`waiting`, `thinking`, `writing`, `compacting`), so the status row's seconds are those of the current activity, not of the turn. `view.fit` (`src/ui/view.zig`) shares the rows out. `nextChange` repaints once a second while a turn runs.
- On `tool_end`, `App` removes the running row and adds a card from `cards.card` (`src/ui/cards.zig`, 1,081 lines) or `task_cards.card` for `task`. `cards.Finished` holds `name`, `arg`, `status`, `elapsed_ms`, `content` and optional `changes`. The card's first line is `<mark> <name>  <arg>  (<status, ><time>)`; the argument is cut first. Then come up to `max_diff_lines` (40) diff lines or `max_output_lines` (5) output lines.
- `changes` is set only for the call that asked permission (`Bridge.allowed` in `src/ui/bridge.zig`, `toolEnd`): in `accept-edits` and `auto` an edit runs without asking and its card has no diff. So the UI cannot count `+`/`−` lines for every edit from what it has.
- A tool returns `tools.Output{ text, status }` (`src/tools/tool.zig:169`); the registry turns it into `chat.ToolResult{ call_id, name, content, status }` (`src/shared/chat.zig:17`), which is sent to the model and written to the session. The agent reports a finished call through `Surface.onToolFinish(call, result, elapsed_ms)` (`src/agent/surface.zig:103`, called in `src/agent/loop.zig`); the bridge's `onToolFinish` → `toolEnd` builds the `tool_end` item. `content` reaching the UI is capped (`max_output_bytes`), so counting lines of a long output in the UI would be wrong.
- Built-in tools and their main argument are listed in `cards.known_tools`: `read`, `write`, `edit`, `apply_patch`, `glob`, `grep`, `shell` (also `action` `status`/`stop`, `background`), `web_fetch`, `todo`, `question`, `read_tool_result`, `skill`; plus `task` and MCP tools.
- The line diff the cards show is `src/ui/diff.zig` (`compare(arena, old, new, budget)` → `Walk`, with `Budget{ left = 1 << 26 }`); it imports only `std`. The tools have no line counts today: `edit_apply.Applied` is `{ text, strategy, count }` and `patch.applyHunks` returns bytes.
- The session writer `session/record.zig` (`encodeLine`) serializes `chat.Message`, with its `tool_result`, by reflection (`std.json.Stringify.value`), so any field added to `chat.ToolResult` would be written to every session log line. `shell` output ends with `[exit code N]`; `grep` prints `no matches for <pattern>`.
- Usage reaches the UI as `usage` items (`chat.Usage`: `input_tokens`, `output_tokens`, …) and goes into `runtime.Ledger` (`src/runtime/ledger.zig`; `rows[].cost` in 10⁻¹² dollars, `unpriced`). `footer.tokens` writes `950`, `12.3k`, `4.5M`; `footer.money` writes `$0.0400`, `$1.24`.
- `docs/ui.md` describes the live rows, the cards, and the footer.

## Scope and Non-Goals

- In: the turn status row; running-tool rows with up to 2 rows of argument; a summary on built-in tools' cards; the end-of-turn line; `docs/ui.md`.
- Out: streaming a running tool's output to the UI (its own later project); summaries for MCP tools, `todo`, `question`, `task` (as approved) and `skill` (it only loads instructions); changing `cx ask`, `cx acp` or the session log; colour themes; showing reasoning text.

## Global Constraints

- Zig `0.17.1` only; no dependencies.
- No source file over 1,500 lines (`scripts/check-file-size.sh`); `src/ui/app.zig` is at 1,339, so new UI state and rows go in a new file.
- Cross-module imports only through front doors (`scripts/check-boundaries.sh`).
- No network or blocking disk I/O added; `cx --help`/`--version` start time unchanged (≤ 5 ms median).
- Every buffer and list has a hard cap: a summary is at most 64 bytes.
- A summary is written by cx from numbers and fixed words only: never text from a file, command output, a URL, or the model. It is never sent to the model and never written to the session log.
- Test names carry `LA R<n>`.
- `task ci` passes before every commit.

## Requirements

- **R1** A built-in tool's result may carry a summary of at most 64 bytes and, for a call that changed files, the paths it changed with its added and removed line counts; the tool sets them. They reach the UI with the finished call. They are not part of what is sent to the provider and not part of the session log. A tool that sets neither behaves as today.
- **R2** The built-in tools set these summaries for an `ok` call (counts in decimal, `−` is U+2212):
  - `edit`: `+<added> −<removed>` (lines added and removed by the change);
  - `write`: `new, +<lines>` for a new file, else `+<added> −<removed>`;
  - `apply_patch`: `<n> files +<added> −<removed>` (`1 file` for one);
  - `read` and `read_tool_result`: `<n> lines` (`1 line`; lines returned), `binary`, or `empty`;
  - `grep`: `<n> matches` (`1 match`), or `no matches`; `, stopped` follows when a limit cut the search short;
  - `glob`: `<n> files` (`1 file`), or `no files`; `, stopped` follows when a limit cut the search short;
  - `shell` run: `exit <code>`, `killed`, or `timed out`; with `background`: `job <id> started`; `action` `status`: `job <id> running` or `job <id> exit <code>`; `action` `stop`: `job <id> stopped`;
  - `web_fetch`: `<http status> · <size>` with size as `950 B`, `34 KB`, `1.2 MB`.
    The added and removed lines are those of `line_diff.compare` between the file's text before and after the call, the same comparison the card's diff uses, so a card's diff and its summary agree. When the comparison runs out of its budget, the summary is `changed` and the call adds its paths but no line counts to the turn.
  A failed, denied or cancelled call has no summary. MCP tools, `todo`, `question`, `skill` and `task` set none.
- **R3** A card's first line shows the summary after the argument and before the time: `✓ edit  src/foo.zig  +42 −7  (12 ms)`. When the width is short, the argument is cut first, then the summary; the mark, the name and the time are never cut. A card without a summary is unchanged.
- **R4** While a turn runs, the status row is always shown, also while tools run: `• <activity> · <turn time> · <tokens> tokens`. `<activity>` is as today (`waiting for the model`, `thinking`, `writing`, `compacting…`, or the retry text). `<turn time>` counts from when the turn started: `<s> s` under a minute, `<m>m <ss>s` under an hour, `<h>h <mm>m` from an hour. The tokens part is the sum of input and output tokens of this turn's usage reports, written with `footer.tokens`, and is left out until the first report.
- **R5** Each running tool has its rows under the status row: `  • <name>  <argument>  <s> s`. An argument that does not fit continues on one more row starting with `↳`; at most 2 rows per tool; the rest is cut with `…`. The seconds are the tool's own.
- **R6** When the region has fewer than 10 rows, each running tool gets 1 row. When the tool rows do not all fit, the last shown row is `  + <n> more running`. The composer and the footer keep their rows as today.
- **R7** When a turn that ran at least one tool ends, one dim line is written to the transcript after the turn's last output: `done in <turn time>` then, each only when it has something, ` · <n> tools` (`1 tool`), ` · <n> files changed +<added> −<removed>` (`1 file changed`), ` · <tokens> tokens`, ` · <cost>`. A stopped turn starts `stopped after <turn time>`, a failed turn `failed after <turn time>`. A turn that ran no tool writes no line.
- **R8** The counts in R7: every finished call of the turn counts as one tool, a `task` as one (its children are not added). Files changed are the distinct paths changed by `ok` calls of `edit`, `write` and `apply_patch`, with the sum of their added and removed lines. The cost is the turn's share from the ledger, written with `footer.money`, and is left out when any of the turn's usage had no price. Usage of a compaction during the turn counts toward tokens and cost; time spent compacting or retrying counts toward the turn time.
- **R9** `docs/ui.md` describes the status row, the running-tool rows, the card summary and the end-of-turn line.

## Design

**Summary on results (R1, R2).** `chat.ToolResult` does not change, because the session writer serializes it by reflection. Instead, `src/tools/` gets `Shown = struct { summary: []const u8 = "", change: ?Change = null }`, with `Change = struct { added: u32, removed: u32, paths: []const []const u8 }` (the project-relative paths the call changed, at most 64; more are counted in `added`/`removed` but not named). `tools.Output` gains `shown: Shown = .{}`, allocated in the call's arena. The registry returns it beside the `chat.ToolResult` it builds; the agent loop keeps it in the call's slot next to the result and passes it to `Surface.onToolFinish(call, result, elapsed_ms, shown)`, a new parameter (`src/agent/surface.zig`, `onToolFinishFn`). Nothing in the session or provider path receives a `Shown`. The bridge's `toolEnd` copies `shown.summary` (cut to 64 bytes, made printable with `picker.oneLine`) into a new `cards.Finished.summary`, and `shown.change` (paths copied into the item's arena) into a new `cards.Finished.change`. The terminal's turns run through `LockedSurface` (`src/subagent/child_surface.zig`, installed by `runner.init` in `src/subagent/runner.zig`), whose `onToolFinish` forwards the parent's calls to the bridge: it must forward `shown` unchanged. Only `ChildSurface` (a sub-agent's own calls, which reach the UI as task-card lines), `src/acp/surface.zig` and `cx ask` ignore it.

**Line counts.** `src/ui/diff.zig` moves to `src/shared/line_diff.zig` unchanged; `src/ui/diff.zig` re-exports it, so the cards keep their code. `edit`, `write` and `apply_patch` count `added` and `removed` lines with `line_diff.compare` between each changed file's old and new text, with a `Budget` per call.

Each built-in tool sets its summary where it builds its `Output`, from counts it already has: the edit and patch code from the applied change (`edit_apply.zig`, `patch.zig`), `read` from the lines it returns, `grep`/`glob` from their result counts, `shell` from the exit status, timeout and job id, `web_fetch` from the status and body size. A small shared helper in `src/tools/` formats `+a −r`, plurals and sizes.

**Card line (R3).** `cards.card` adds the summary as its own span between the argument and the time; `cutMarked` cuts the argument first, then the summary.

**Turn state and rows (R4–R8).** A new file `src/ui/turn_stats.zig` holds `Turn`: start time, tool count, a capped map of changed paths (at most 4,096; more are counted, not named) with added/removed sums, token sum, cost sum and an `unpriced` flag. `App` keeps one `?Turn`: set when a turn starts; on each `tool_end` the tool count goes up by one and, for an `ok` card with a `change`, its paths go into the map and its `added`/`removed` into the sums (the summary text is never parsed); on each `usage`, the tokens and the cost from `gateway.prices.cost` are added, as the ledger does, and `unpriced` is set when there is no price. `turn_stats` also builds the rows: `statusRow` (R4), `toolRows` (R5, R6) and `doneLine` (R7). `App.frame` calls them in place of the inline `progress` calls; `view.fit` gets the tool row count from `toolRows`. When the turn ends (`turn_end`), `App` adds `doneLine` to the transcript as a dim note when the tool count is above 0, then clears the turn. The turn time uses a separate `turn_since`, so `app.since` keeps its meaning for `working`.

**Errors.** Out of memory while building a summary: the tool's result is unchanged and the summary is empty. A summary over 64 bytes is cut at a UTF-8 boundary. A path map at its cap stops naming paths but keeps counting.

**Files.** `src/tools/tool.zig`, `src/tools/registry.zig`, the built-in tool files, a new `src/tools/summary.zig`; `src/shared/line_diff.zig` (moved from `src/ui/diff.zig`); `src/agent/surface.zig`, `src/agent/loop.zig`, `src/subagent/child_surface.zig`; `src/ui/bridge.zig`, `src/ui/cards.zig`, `src/ui/app.zig`, new `src/ui/turn_stats.zig`; `docs/ui.md`; tests beside each, and one e2e test in `tests/e2e/ui.zig`.

## Acceptance Criteria

- R1 → unit tests: a tool's `Output.shown` reaches `cards.Finished.summary` and `.change` through the registry, the agent loop, `LockedSurface` and the bridge; `chat.ToolResult` has no new field, and the session log line of a call whose tool set a summary does not contain the summary text.
- R2 → one unit test per built-in tool and case listed (including `no matches`, `no files`, `timed out`, `job 2 started`, a new file, binary and empty reads, `read_tool_result`), checking the exact summary text; failed, denied and cancelled calls have `""`; for an edit that asked permission, the `+`/`−` counts equal the added and removed rows of the card's diff; a comparison over budget gives `changed`.
- R3 → `cards.card` tests at widths 80 and 30: `✓ edit  src/foo.zig  +42 −7  (12 ms)`; the argument is cut before the summary; a card with no summary equals today's output.
- R4 → `turn_stats` tests of the status row at 12 s, 72 s and 3,725 s, with and without a usage report, and while a tool runs.
- R5 → a test with a 200-character shell command: two rows, the second starting `↳`, ending `…`.
- R6 → a test with 9 rows and four running tools: one row each, then `+ 2 more running`, composer and footer kept.
- R7 → `doneLine` tests: all parts; no files; no price; stopped; failed; and an `App` test that a turn with no tools writes no line.
- R8 → a test with two edits of the same path and one of another: `2 files changed`, sums added; a `task` counts as one tool; a compaction's usage is added.
- R9 → `docs/ui.md` has the status row, running-tool rows, card summary and end-of-turn line (reviewed).
- All → e2e test `LA: a turn with a shell command and an edit shows the counts and the done line` in `tests/e2e/ui.zig` with the fake provider; `task ci` exits 0.

## Risks

- **A summary leaking file or command text.** Mitigation: summaries are built only from integers and fixed words in `src/tools/summary.zig`; the session and provider tests in R1 check it never leaves the UI path.
- **The summary reaching the session or the model.** Mitigation: it travels in `Shown`, beside the result, never in `chat.ToolResult`; the R1 test checks the session line.
- **Diff cost on large files.** Mitigation: the per-call `Budget`; over budget the summary is `changed`.
- **Row budget on small terminals.** Mitigation: R6 and `view.fit` keep composer and footer; tests at 9 rows.
- **Counts that look wrong after a partial apply_patch.** Mitigation: a failed patch has no summary (R2) and adds nothing (R8).
