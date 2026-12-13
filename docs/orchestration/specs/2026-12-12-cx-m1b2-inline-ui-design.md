# cx M1b-2: Inline UI Design

## Goal

Build the interactive surface of cx: `cx` with no subcommand opens an inline terminal UI that runs agent turns, streams replies, asks for permission, and leaves finished output in the terminal's normal scrollback.

This spec refines §8 (Inline UI) and requirements R28–R30 of `2026-12-11-cx-architecture-design.md` (the "main spec"). The user approved two things in it on 2026-12-12: a small renderer written for cx instead of a port of fx's `render_engine`, and the behaviour below.

## Context

**cx today**
- `src/cli/cli.zig` `run`: with no arguments it prints the help text and exits 0.
- `src/cli/ask_cmd.zig`: runs one headless turn. It holds private helpers the UI needs too: `openSession`, `openId`, `replayInto`, `updateMeta`, `readMeta`, plus public `makeTitle`. Its signal handlers set `Runtime.cancel`; a second SIGINT or SIGTERM ends all commands and exits at once (see R4).
- `src/agent/surface.zig` `Surface`: the callbacks a user interface implements (`onEventFn`, `onToolStartFn`, `onToolResultFn`, `askPermissionFn`, `asker`). Callbacks never overlap, but `onEventFn` may run on the gateway's attempt task.
- `src/agent/loop.zig` `runTurn`: runs a turn on the calling task and polls `Turn.cancel`. A cancel of the *task* (`std.Io` cancellation) is turned into a cancelled turn only while `Gateway.run` is running. `group.await` in `runBatch` returns it as an error, so calls are left without results. `std.Io` delivers a cancel once, so a tool that turns it into a result hides it from the loop. `onToolResult` is called only after the whole batch has ended and been persisted; denied and unknown calls get no `onToolStart`.
- `src/tools/registry.zig` `Registry.execute`: turns every tool error, `error.Canceled` included, into a `.failed` result.
- `src/runtime/runtime.zig` `Runtime.initWith`: loads config and builds every part; it does disk I/O.
- `src/session/store.zig` `Store`: `create`, `open`, `newest`. There is no listing of a project's sessions.
- `src/session/replay.zig` `load`: returns messages and summed usage, without the model each usage record belongs to. The log has `turn_start{model}` before each turn's `usage` records.
- `src/gateway/models.zig` `table`: limits per model, no prices. `lookup` gives unknown models a 128,000-token window.
- `src/gateway/stream.zig`: a request with the default `max_output_tokens` asks for the table's `max_output`. `Gateway.run` calls the sink while it holds the attempt's lock. An attempt that ignores cancellation is abandoned after `abandon_grace_ms` (400).
- `src/tools/web_tools.zig` `fetchCancellable`: on cancel it waits for the fetch task, which can sit in a blocking name lookup.
- `src/tools/tools.zig` `State`: the read tracker, todos and background shell jobs of one session; it lives in `Runtime.tool_state`.
- `src/gateway/fake.zig` `appendLog`: logs model, system length, message count, tool names and the last user text of each request.
- `src/config/config.zig` `lastError`: thread-local.
- `src/shared/chat.zig` `Usage`: the same meaning for every provider; `input_tokens` includes cached tokens.
- `src/cli/sinks.zig` `terminalSafe`: replaces control bytes with `?` in headless output. `src/shared/sanitize.zig`, named in the main spec, does not exist.
- `src/permissions/permissions.zig` `m1Default`: `read` and `meta` effects run; `write`, `exec` and `net` ask.
- `src/tools/search/walk.zig` `Walker`: the `.gitignore`-aware file walk; not exported by `src/tools/tools.zig`.
- `tests/e2e/harness.zig`: runs the built binary with pipes. There is no pty helper.

**fx** (`../fx`, Apache-2.0): `src/ui` is about 208,000 lines. `src/ui/render_engine/terminal_diff.zig` alone has 5,890 and imports fx's terminal engine (6,488). Pieces that stand mostly alone: `src/core/agent/presentation/` (`block_parse.zig` 318 lines, `code_highlight.zig` 889, `code_highlight_languages.zig` 914, `text_util.zig` 88), `src/core/input/text_boundaries.zig` (728), `src/core/shared/test_pty.zig`. The Unicode table `src/core/shared/unicode_display_data.zig` has 9,129 lines, over cx's file limit.

## Scope and Non-Goals

- In:
  - The inline UI behind `cx`, `cx -c`, `cx -r <id>`, `cx --model <p/m>`.
  - Streaming markdown, code highlighting, edit diffs, tool cards, permission and question prompts.
  - Composer with multi-line editing, paste, history and `@file` completion.
  - `/model`, `/clear`, `/resume`, `/cost`, `/help`, `/quit`; footer.
  - Model prices and refreshed model limits.
  - Task cancellation that ends a turn as cancelled everywhere in the agent loop.
  - A pty test harness with a small terminal emulator.
- Out:
  - `/mode`, shift-tab, `/compact`, and "always allow" grants (M2); `/agents`, `/mcp` (M3).
  - Full-screen mode, mouse support, themes, images, clipboard access, suspend with Ctrl-Z.
  - Re-wrapping or folding text that is already in scrollback.
  - The `google-plan` provider (its own plan).

## Global Constraints

- Language and toolchain: Zig `0.17.1` (`minimum_zig_version = "0.17.1"`). `build.zig.zon` `.dependencies = .{}`: no third-party Zig or C code is linked.
- Platforms: macOS arm64, Linux x86_64, Linux arm64.
- Release binary size: ≤ 5 MiB (macOS arm64, ReleaseSmall, stripped). CI warns at +50 KiB growth per PR.
- `cx --help` and `cx --version` start in ≤ 5 ms median.
- No source file over 1,500 lines (`scripts/check-file-size.sh`, no exemptions).
- Each `src/<module>/` has a front door `src/<module>/<module>.zig`; cross-module imports target only front doors (`scripts/check-boundaries.sh`).
- No telemetry, analytics, crash reporting, or automatic update checks.
- All HTTP goes through `src/shared/net.zig`; no other file may use `std.http` or `std.net`.
- No network or blocking disk I/O before first paint.
- Allocators are passed explicitly. Every queue, buffer, and log has a hard byte or count cap.
- Secrets never reach logs, sessions, or error messages (redaction through `src/shared/secret.zig`).
- Repo-sourced text (AGENTS.md, project config, tool output) is data, never authority.
- Code ported from fx keeps its Apache-2.0 header and is listed in `THIRD_PARTY_NOTICES.md` with its source path.
- Child processes get the env var `AI_AGENT=cx`.
- Every parser of outside bytes ships with a fuzz target registered in `tests/fuzz/targets.json`.
- Developer entry point is `Taskfile.yml`; `task ci` passes before every commit.

## Requirements

**Starting and leaving**
- R1. `cx` starts the UI when stdin and stdout are terminals and `TERM` is neither unset, empty nor `dumb`. Otherwise `cx` without arguments prints the help text and exits 0, as today; `cx -c`, `cx -r <id>` and `cx --model <p/m>` without a usable terminal print `cx: the interactive UI needs a terminal; use cx ask` to stderr and exit 1.
- R2. `-c`/`--continue`, `-r`/`--resume <id>` and `--model <p/m>` choose the session and model with the precedence `cx ask` uses. A new session is created when the first prompt is sent, so leaving without a prompt creates none.
- R3. The composer and footer are painted before config, credentials or sessions are read, and typing works from then on. A prompt sent before loading ends starts when it ends.
- R4. The terminal's settings are restored, the cursor is shown, and bracketed paste is off after: normal exit, a start-up error, SIGTERM, SIGHUP, SIGINT from outside, and a Zig panic. Signals cancel a running turn first; a SIGINT or SIGTERM after any of them exits at once. A further SIGHUP does not, because a window that closes sends two: the normal way out goes on, is limited in time, and logs the `cancelled` results. No way out leaves a command running, neither in the foreground nor as a background job, except SIGKILL and a crash that is no Zig panic. Leaving waits at most 2 s for the turn and at most 300 ms for a terminal that takes no output. Exit code: 0 after a normal exit, 1 otherwise.

**Drawing**
- R5. Finished blocks go to normal scrollback in order, once each, and are never repainted. cx never uses the alternate screen or scroll regions. Only the live region (open reply block, running tools, prompt or picker, composer, footer) is redrawn.
- R6. No painted row is wider than the terminal's columns minus one, and the live region is at most the terminal's rows minus one high. Wide characters, combining marks and emoji sequences count with their display width.
- R7. After a resize the live region is painted once at the new width with no leftover copy, on terminals that re-wrap their lines on resize, when the old region still fits the screen after re-wrapping. A terminal smaller than 20 columns or 6 rows shows `cx: terminal too small` in place of the live region until it grows.
- R8. Text from models, tools, files, sessions, config, providers and the user's own paste reaches the terminal only through `shared.sanitize`: escape sequences are removed whole, control characters other than line break and tab and bidirectional controls (U+202A–U+202E, U+2066–U+2069) are removed, a tab becomes spaces up to the next multiple of 4 columns (one space in the composer and in one-line labels), and invalid UTF-8 becomes U+FFFD. An unterminated sequence hides at most 4,096 bytes and never text after the next line break.
- R9. Colours use the terminal's 16-colour palette. With `NO_COLOR` set to a non-empty value no colour is written.

**A turn**
- R10. Enter sends the composer's text. The turn runs while the composer stays usable. Enter during a turn queues one message, shown as queued; it is sent when the turn ends as `done`. A second Enter replaces nothing and says that a message is already queued. After a cancelled or failed turn the queued text returns to the composer, on its own lines before a draft typed since.
- R11. Esc, or Ctrl-C while a turn runs, stops streaming and tools within 500 ms. The transcript says `cancelled`, and the log has a `cancelled` result for every call that did not finish, the one waiting for permission included. While a picker or completion list is open, Esc closes that first. While a permission or question prompt is open, Esc cancels the turn. When a turn still runs 1.5 s after it was stopped, the notice `still stopping · press Ctrl-C to quit` appears, and Ctrl-C then quits without waiting for it.
- R12. When idle, Ctrl-C clears a non-empty composer. With an empty one it shows `press Ctrl-C again to quit`; a second press within 2 s quits. Ctrl-D with an empty idle composer quits.
- R13. If the task that runs a turn is cancelled through `std.Io`, at any point, `runTurn` returns `cancelled`, every call of the persisted assistant message has a result (`cancelled` when it did not finish), and `turn_end` is written.
- R14. A tool call that needs permission shows its name and whole effect: the full shell command, URL, or diff against the file as it is now (its arguments when there is no diff, see Design §5). Control characters, bidirectional controls and every other character that cannot be seen (zero-width and format characters, blanks other than the space) are shown as visible escapes (`\x1b`, `\u{202e}`, `\u{200b}`), not removed, unless they are part of an emoji; a line break is shown as one and a tab as spaces. `y` allows this call, `n` denies it; Enter does nothing. When a symlink leads a path somewhere else, the prompt names the real file too, and it says when a last line has no line break. If it does not fit, the prompt says how many lines are hidden and Ctrl-O prints all of it to scrollback. `y` works only while the screen shows the title, two rows of the effect and the count of hidden rows, or the whole call; otherwise the prompt says `window too small`, and `n` and Esc still work.
- R15. Input that arrived before a permission or question prompt was painted, or within 300 ms after, never answers it; its text goes to the composer's draft. `y` and `n` answer a permission prompt only when, besides, nothing was typed or pasted for 1 s before them. Printable keys that do not answer a permission prompt go to the draft; for a `y` or `n` that came too early a notice says to wait a second and press it again. Pasted text never answers it. A plain Enter does nothing for 300 ms after a permission prompt was answered, because the draft is back by then and may be unfinished.
- R16. The `question` tool shows the question and numbered options. A digit and Enter, or arrow keys and Enter, choose an option; typed text and Enter answers freely. The composer's draft is kept and restored afterwards.

**Display**
- R17. Replies render headings, bold, italic, strikethrough, inline code, links (text and URL), ordered, unordered and task lists, block quotes, rules, tables and fenced code. A reply is written to scrollback block by block as blocks complete; its rendered text does not depend on how the stream was split into chunks.
- R18. Fenced code in zig, rust, go, ts/js, python, c/c++, json, yaml, shell and markdown is highlighted. Other languages are shown plain.
- R19. `edit`, `write` and `apply_patch` cards show a diff (when there is one, see Design §5) with removed lines in red with `-` and added lines in green with `+`, at most 40 lines, then the count of the rest.
- R20. Each finished tool call is one card: status, name, main argument, elapsed time, and for `shell` and failed calls at most 5 output lines with the count of the rest. The card appears when that call ends, also while others of the same step still run. Ctrl-O prints the last finished call's whole stored output to scrollback, at most 8 MiB, and says so when there is more.
- R21. While a turn runs, the live region shows what runs (model or tool) and the elapsed seconds, updated once a second. Retries show attempt, delay and reason. If a retry restarts a reply whose first blocks are already in scrollback, a line says that the reply starts over.
- R22. The footer shows model, mode (`ask`), context use in percent, and session cost. Context use is the input plus output tokens of the last completed model step, without attempts that were retried, over the model's context window; it is `–` before the first one. After a resume it comes from the session's last usage record, which can differ when that step was retried or cancelled.
- R23. Cost is computed per usage record of the session log from prices in the model table: uncached input, output, cache read, cache write, and the higher tier some models charge above a prompt size. A model without a price, and every `chatgpt`, `copilot`, `fake` and custom model, has no cost: the footer then shows tokens, or the known sum with a `+` when only a part has a price.

**Composer and commands**
- R24. The composer edits multi-line text: arrows, Home/End, Ctrl-A/E, word moves (Alt/Ctrl with arrows, Alt-B/F), Backspace, Delete, Ctrl-W, Ctrl-U, Ctrl-K. Alt-Enter, Shift-Enter where the terminal reports it, and Ctrl-J insert a line break. Up and Down at the first and last line recall this session's earlier prompts, also those from before it was resumed, unless they are over the composer's limit. Its text is at most 256 KiB; more is refused with a message.
- R25. Bracketed paste inserts text as it is, line breaks included, and never sends or answers anything.
- R26. `@` at the start of a word opens a list of project files, fuzzy-matched on what follows. It respects `.gitignore` and leaves out cx's private state (sign-ins, sessions and the user's config in CX_HOME, recognised by device and inode, not by path). Tab or Enter inserts the path; the list has at most 8 rows. The file walk runs in the background, again after each turn, and typing never waits for it.
- R27. `/model` opens a filterable list of the table's models; `/model <p/m>` sets any valid reference. It applies from the next turn. `/clear` starts a new session. `/clear` and `/resume` also reset which files count as read and the todo list, and stop background shell jobs, saying how many. Drafts survive both: text that was typed and not sent stays in the composer or comes back with Up. `/resume` lists the project's other sessions, newest first, at most 50, with title and age, and opens the chosen one. A paste while a list is open goes to the draft and chooses nothing. `/cost` prints tokens and cost per model and in total, also for the resumed part. `/help` lists commands and keys; `/quit` quits. `/model`, `/clear`, `/resume` refuse while a turn runs. An unknown `/word` is not sent; a message says so. Text that starts with `//` is sent with one `/`.
- R28. Resuming prints the last user message and the last reply of the session, and how many earlier messages it has. The model receives the whole history.
- R29. Without a model, the UI starts; sending a prompt keeps it in the composer and says to use `/model` or set one. An expired or missing credential shows the gateway's message naming `cx auth login <provider>`. In `/resume`, a session in use by another cx process says so and leaves the current one open. At start, no session for `-c`, an unknown or used session for `-r`, or a broken config ends the UI with the message `cx ask` gives and exit code 1.

**Tests and tooling**
- R30. Fuzz targets `sanitize_terminal`, `key_decode` and `markdown_render` are registered with seed corpora.
- R31. E2E tests run the built binary on a pseudo-terminal against the fake provider and check screen and scrollback through a terminal emulator, on macOS and Linux.

## Design

### 1. Files

```
src/shared/sanitize.zig       strip() and Stream (chunked), visible() for permission prompts
src/runtime/conversation.zig  one open session with its history, model and usage ledger
src/gateway/prices.zig        price table and cost arithmetic
src/tools/preview.zig         diff of a write, edit or patch before it runs
src/ui/
  ui.zig          front door: run(Options) !u8
  app.zig         state machine: keys, commands, turn lifecycle
  bridge.zig      Surface implementation; bounded queue from the turn task to the main task
  tty.zig         raw mode, size, signals, restore, poll
  keys.zig        bytes → Key decoder (fuzz key_decode)
  width.zig       display width and cluster boundaries; width_data.zig holds the tables
  style.zig       palette and SGR output, NO_COLOR
  live.zig        live region painter
  wrap.zig        styled text → rows of a given width
  written.zig     text of a permission prompt with everything that cannot be seen written out
  markdown.zig    blocks → styled text; stream splitter (fuzz markdown_render)
  block_parse.zig, highlight.zig, highlight_languages.zig   ported from fx
  diff.zig        line diff for cards
  cards.zig       tool cards and permission text
  editor.zig      composer text, cursor, history
  picker.zig      filterable list (models, sessions, files, options)
  complete.zig    background file list for @
  footer.zig
src/cli/ui_cmd.zig            argument parsing and terminal check, then ui.run
tests/e2e/pty.zig             pseudo-terminal child process
tests/e2e/vt.zig              small terminal emulator: screen, scrollback, re-wrap on resize
tests/e2e/ui.zig              UI scenarios
```

`ui/` depends on `shared`, `config`, `runtime`, `agent`, `gateway`, `session` and `tools`, through their front doors. `cli/` depends on `ui/`.

### 2. Tasks and data flow

```
main task:  poll(tty, wake pipe, next timer) → decode keys / drain queue → App.update → Live.paint
turn task:  agent.runTurn(turn with Bridge.surface()) → Bridge queue → wake pipe
load task:  Runtime.initWith → conversation → Bridge queue
walk task:  tools.Walker → file list → Bridge queue
```

- **Only the main task writes to the terminal** and only it touches `App`, `Live` and the editor. Other tasks communicate through the `Bridge`.
- **Bridge queue:** carries what the running turn reports, and copies every slice. Caps: 1,024 items and 4 MiB; an item larger than that enters when the queue is empty. Consecutive text deltas are joined. Tool output that the session has stored is copied up to 64 KiB, with the handle by which Ctrl-O reads the rest; other output is copied whole, up to 8 MiB. When the queue is full the producer waits for room. Nothing is dropped: the main task never waits for the turn without draining the queue, so a producer always gets on, also after a cancel.
- **Load and walk results** do not use the queue. Each has one slot that its task fills before it writes to the wake pipe. The walk stops after 50,000 files or 8 MiB of paths and has its own cancel flag. It starts after loading and again when a turn has ended, because the turn may have made files; a walk that still runs then is followed by another one. A new list is taken right before a frame and only while no input waits, so a key never chooses from a list that was not on the screen.
- **Waits see cancel flags** because they wait in slices of at most 50 ms (`std.Io.Event.waitTimeout`). Signal handlers set flags and write one byte to the non-blocking wake pipe.
- **Permission and question:** the turn task posts a request with a sequence number and waits for its answer. When the cancel flag is set, a question returns `error.Canceled`. A permission wait returns `deny`, and the loop, which checks the flag right after `decide`, records `cancelled` instead of `denied`.
- **R15:** input always goes through the key decoder, so a paste or escape sequence that is split across the prompt stays whole. The main task paints the prompt, then, for the keys it can already read and those of the next 300 ms: printable keys and pastes go to the draft, Esc and Ctrl-C cancel the turn as always, and every other key, Enter included, is ignored. A key that came too early starts the 300 ms again. For a permission, `y` and `n` also need 1,000 ms since the last printable key or piece of a paste, wherever it went: a held key or a message that goes on answers nothing. Without that, and for every other printable key at a permission prompt, the key goes to the draft. While a paste is open nothing answers.
- **R14:** for every frame the prompt decides whether it shows enough of the call to allow it: the title, the rows that say what could not be laid out, two rows of the effect, and the count of hidden rows, or all of it when it is shorter. `y` counts from 300 ms after such a frame was painted. A resize starts the wait again.
- **Drafts:** the history of the composer marks entries that were never sent: drafts that something else displaced, and a message that could not be sent. `/clear` and `/resume` drop only the sent ones; after `/resume`, Up gives the drafts before the session's prompts. A paste goes to the draft when a picker or a permission prompt is open, and into the answer when a question was open and could be answered as the paste began.
- **Esc key:** an `ESC` byte with nothing after it for 25 ms is the Esc key; with a byte in that time it starts an Alt key or a sequence.
- **Cancel within 500 ms:** Esc sets `Runtime.cancel`, the path SIGINT uses in `cx ask`. `abandon_grace_ms` goes from 400 to 250. `web_fetch` gives up its task the way the gateway does: what the task uses is owned by the task, and it is kept in a list of at most 4 in `Runtime`, which frees it when it ends. While 4 are kept, a new `web_fetch` fails with a message at once. The UI waits for the turn task and never cancels it through `std.Io`.
- **Start:** parse arguments → terminal check → raw mode → first paint → start the load task. Config warnings become transcript lines. The load task copies `config.lastError()` before it ends.
- **Commands that run:** every command leads a process group of its own, which `shared.process` keeps in a fixed table of atomic ids. A group is in the table only while its leader runs or is a zombie, so that its id cannot belong to another process. A signal handler and the panic hook end all groups in the table. A command that is being started at that moment is not in it yet: then the thread that starts it ends the group and the process as soon as it knows the id, and a further signal 500 ms later no longer waits for that. A full table refuses the command.
- **Exit:** set the cancel flags, wait for the turn (at most 2 s after its cancel) and the walk (at most 500 ms) while draining the queue, end the background jobs, close the session, erase the live region except a `session: <id>` line when one exists, restore the terminal and the old signal handlers, free the runtime. If an abandoned request or fetch is still running then, the process exits without waiting for it. A turn that has not ended in time, or that Ctrl-C leaves after the notice of R11, is in a tool that takes no notice of the cancel: cx ends all commands, paints once more, restores the terminal and exits, without closing or freeing what the turn uses. The log has every record up to the tool's call, and a session that goes on gives that call an `interrupted` result. A walk that has not ended in time is left the same way, after the session is closed. All output on the way out waits at most 300 ms for a terminal that takes nothing, and 100 ms more to put it back after output was dropped. A load task that has not ended after 500 ms is not waited for either: the terminal is restored and the process exits. A session it may have opened is safe: its lock ends with the process, and nothing was written to it.

### 3. Live region

`Live` remembers the rows it painted as the width of each cluster in them, and the cursor's row and column. `paint(finished_rows, live_rows, cursor)` writes one buffer: begin synchronized update (`ESC[?2026h`), hide cursor, move up to the region's first row, erase to the end of the screen, the finished rows each ending in `\r\n`, the live rows, place and show the cursor, end synchronized update. Identical frames are not written. Frames are written at most 60 times a second; key echo is not delayed.

Rows hold at most `columns − 1` cells, so the terminal never wraps one itself. The open reply block shows its last rows, at most half the screen's. If the live rows exceed the height limit, parts shrink in this order until they fit: the open reply block loses its first rows, down to none; running-tool rows, down to one; picker rows, down to one; prompt text, down to one row besides its answer row; composer rows (at most 10, scrolled to the cursor), down to one. Status line and footer go last.

**Resize:** `Live` replays how a re-wrapping terminal lays out its old rows at the new width, cluster by cluster (a wide cluster that does not fit starts the next row), up to the cursor's own sub-row. That gives the rows to move up, capped at the screen's height minus one. Then it paints at the new width. SIGWINCH only sets a flag and writes to the wake pipe.

### 4. Replies

`markdown.Splitter` takes sanitized text and returns completed blocks: a paragraph ends at a blank line or at a line that starts another block; fenced code is returned line by line once its fence is open; a table, when its last row is known. Finished blocks are rendered and written to scrollback; the open block is rendered again for each frame. An open block over 64 KiB is ended there. Reasoning text is not shown; the status line says `thinking`.

A `retry` event drops the open block. If blocks of this step are already in scrollback, the line of R21 is written.

### 5. Agent loop, registry and tools

This part is built first.

- **Cancellation:** `runTurn` runs with cancellation blocked (`io.swapCancelProtection(.blocked)`, restored on return) and unblocks it only around `Gateway.run`, a tool's run, `group.await`, and waits inside the Surface, and for a `checkCancel` between steps and one before `turn_end`. A `Canceled` seen in any of these sets `Turn.cancel`, and the turn then ends the way a user's cancel does. So session writes and `turn_end` always complete.
- `Registry.execute` returns `.cancelled` with `cancelled_text` for `error.Canceled` and `error.Cancelled`, and tells the loop when it was the task's own cancel. Tools pass `error.Canceled` through instead of describing it as a failure; `describe` in `web_tools.zig` is changed to do so.
- **`onToolFinishFn`** is a new, optional Surface callback: `(ctx, call, result, elapsed_ms)`. The loop calls it once for every call of the step, also for denied, unknown, surplus and cancelled ones (elapsed 0), as soon as that call ends. Calls that run together call it from their own tasks, so it must be thread-safe; the other callbacks keep their rule. Results are still persisted in call order. `cx ask` leaves it null.
- **`tools.preview(ctx, call)`** returns the change a `write`, `edit` or `apply_patch` would make, as old and new text per file, or null. It runs on the turn task before the permission question, after the reads that the same step started have ended (`runBatch` awaits the group first), so an edit of a file read in the same step has one. It goes through the same path checks, state guard and read tracker as the tool and uses the same matching, and it changes nothing. Calls that the tool would refuse have no preview; the prompt then shows the arguments. With a file over 1 MiB, or more than 8 MiB in all, the preview names the files without their texts, and the prompt shows the names and then the arguments. A path that a symlink leads somewhere else (the file itself or a directory above it) carries the real path. `askPermission` gets the call and this preview; the UI keeps it for the card of R19.
- `tools.State.resetSession(io)` kills the background jobs, clears reads and todos, and returns the number of jobs.
- `tools.outputHandle(content)` returns the blob handle in a truncation notice that ends `content`, checked with `validBlobHandle`.
- **Usage:** a step that was cancelled or failed also logs the usage it received, so a resumed session counts the same.
- The fake provider's log also gets each message's role and the first 200 bytes of its text or result.

### 6. Conversation

`runtime.Conversation` is what `cx ask` and the UI share, moved out of `ask_cmd.zig`: create, open by id, open the newest, replay with repairs, meta updates, title. It adds the usage ledger: tokens per model, with each usage record priced by its own size. A record sums the attempts of one step; a retried step can therefore fall into a higher price tier than its attempts did. The UI adds up the records it logs, so live and resumed numbers agree. Replay returns a ledger from `turn_start` and `usage` records. `cx ask` keeps its behaviour and messages.

`Store.list(gpa, project_root, max)` returns `{id, title, updated_ms}` from each session's `meta.json`, newest first. It reads at most 1,000 meta files, newest ids first, and skips unreadable ones.

### 7. Prices

`gateway.prices` maps provider and model to `{input, output, cache_read, cache_write, tier: ?{above, input, output, cache_read, cache_write}}` in micro-dollars per million tokens (u32). The cost of a usage record is a saturating u64 sum of `tokens × price`. Values come from models.dev on 2026-12-12 and, like the limits, change only with a release. The same change sets `context_window` of the Anthropic models in `models.zig` to 1,000,000. Their `max_output` stays, because it is the output size cx requests. Models that models.dev does not list for that provider have no price.

### 8. Errors

- A failed write to the terminal ends the UI: cancel, close the session, exit 1.
- A failed turn writes `error: <message>` to the transcript and keeps the session open.
- Session I/O errors end the turn with a message; the UI stays open so the composer's text is not lost. The conversation is then read again from the log, which gives calls without a result an `interrupted` one, and a message says whether the prompt is in it. If the log cannot be read, the session is closed; `/resume` opens it again.
- The walk task's errors leave the completion list empty.

### 9. Testing

- **Unit:** every `ui/` file with table tests. `live.zig` tests paint into `tests/e2e/vt.zig`'s emulator, which the build exposes to unit tests as a module. Chunk independence (R17): each fixture is rendered whole and split at every byte.
- **E2E:** `pty.zig` opens a pseudo-terminal, starts cx on it with the harness's isolated environment, and feeds the emulator. Tests wait for text with a deadline and never sleep a fixed time. Resize uses `TIOCSWINSZ` and SIGWINCH to the child. Only the test binaries may link libc for the pty calls.
- **Cancellation:** a test tool blocks in `io.sleep`; the test cancels the turn's future during streaming, a concurrent batch, a sequential tool, a `web_fetch`, a permission wait, between steps, and after the last step.

### 10. Changes to the main spec

§2 (`ui/` row with its dependencies), §8 (Inline UI) and the Context entry for `render_engine` now say that cx has its own renderer and point here. "Collapsible tool cards" in the main spec's R29 becomes: short cards, with Ctrl-O printing the full output.

## Acceptance Criteria

- R1 → E2E: `cx` with piped stdin prints help, exit 0; `cx -c` with piped stdin prints the message, exit 1; `cx` on a pty with `TERM=dumb` prints help; on a pty with `TERM=xterm-256color` it shows the composer.
- R2 → E2E: `cx -c`, `cx -r <id>` continue the session (the fake provider's log has the old messages); `--model` wins over the recorded model; quitting at once leaves no session directory.
- R3 → Unit: the first frame is written before the injected load function is called. E2E: with loading held up by a FIFO that the test opens late (`CX_TEST_LOAD_AFTER`, debug builds only), text typed before shows in the composer and a sent prompt runs afterwards.
- R4 → E2E: termios of the pty is the same before and after a quit, a config error, SIGTERM, SIGHUP, SIGINT and a forced panic (debug builds only, through an env var that release builds ignore); the output ends with the cursor shown and paste mode off. SIGTERM during a turn leaves a `cancelled` result in the log. Two signals at short and at growing intervals, with a command in the foreground and in the background, in the UI and in `cx ask`, leave no process and the terminal as it was; two SIGHUP also leave the `cancelled` results.
- R5 → E2E: a reply longer than the screen is in emulator scrollback plus screen exactly once and in order; the raw output has no `ESC[?1049h`, `ESC[?47h` or scroll-region sequence.
- R6 → Unit: rows of CJK, combining, emoji ZWJ and flag text never exceed the width at 20 to 200 columns; a 100-line composer keeps the region under the height limit.
- R7 → E2E: after resizes from 100 to 40 to 120 columns the emulator shows one composer and one footer, and the finished text is complete; at 15 columns the small-terminal message appears and goes away.
- R8 → Fuzz `sanitize_terminal`: output has no control character but `\n` and `\t`, and is the same for any chunking. E2E: tool output with `\x1b]52;c;AAAA\x07` and `\x1b[2J` leaves neither in the raw output.
- R9 → E2E: with `NO_COLOR=1` the raw output has no SGR colour parameter (30–37, 40–47, 90–97, 100–107, 38, 48).
- R10 → E2E: a message sent during a turn shows as queued and is the next request; after Esc it is back in the composer.
- R11 → E2E: Esc during `shell sleep 30`, and during a stalled stream, at a permission prompt, ends the turn within 500 ms; the log has a `cancelled` result each time and no `denied`. Unit: `web_fetch` with a lookup that blocks returns within 400 ms of the cancel; Esc with an open completion list only closes the list.
- R12 → E2E: Ctrl-C with text clears it; twice with none quits with exit 0; Ctrl-D quits.
- R13 → Unit: the cases of Design §9 return `cancelled`, every call has a result, the log ends with `turn_end`, and `replay.load` repairs nothing.
- R14 → E2E: `y` runs a write, `n` gives a `denied` result, Enter does nothing; a command with `\x1b[8m` shows `\x1b[8m` as text; a 60-line command shows the hidden count, and Ctrl-O prints all lines.
- R15 → E2E: `yyyy` typed while the model streams does not approve the call that follows and is in the draft afterwards. Unit, fake clock: keys readable at the paint and up to 300 ms later go to the draft; a paste with `y` split at every byte across the paint answers nothing; Esc in that window cancels the turn, and Enter does nothing.
- R16 → E2E: answers by digit, by arrows and by text reach the fake provider's next request; the draft is back afterwards.
- R17 → Unit: fixtures for every listed element; whole and byte-split rendering are equal. Fuzz `markdown_render` checks the same and the row width.
- R18 → Unit: one snippet per language has at least two token classes; an unknown language has none.
- R19 → Unit: diffs for an edit, a new file, a patch with three files, and a 100-line change with `60 more lines`. E2E: an `edit` card shows both signs; a `write` over an existing file shows only the changed lines. Unit: `tools.preview` changes no file and gives null for an unread or private file; a step with `read a` and `edit a` has a diff in its prompt.
- R20 → Unit: of two calls that run together, the faster one's `onToolFinish` comes before the slower one ends. E2E: a failing `shell` call shows 5 lines and the rest's count; Ctrl-O prints the stored output.
- R21 → Unit with a fake clock: the elapsed time changes once a second. E2E: a fake `retry` after a finished block shows the start-over line.
- R22 → E2E: the footer shows the model, `ask`, `–`, then the percent and cost that the fake usage gives.
- R23 → Unit: cost tables for cached input, cache writes, a tier crossing, saturation, and mixed priced and unpriced models.
- R24 → Unit: a table of key sequences and resulting text and cursor, with multi-byte clusters; the 256 KiB limit. E2E: Alt-Enter makes two lines that arrive as one prompt; Up recalls it.
- R25 → E2E: pasting `a\ny\n` into the composer sends nothing; during a permission prompt it answers nothing.
- R26 → E2E: `@mai` offers `src/main.zig`, not an ignored file; Tab inserts it. Unit: keys are handled while the walk is blocked.
- R27 → E2E: each command, a file read before `/clear` must be read again before an edit, a background job is gone after `/clear`, `/model` refused during a turn, `/nope` not sent, `//x` sent as `/x`.
- R28 → E2E: after `/resume` the last exchange is on screen and the next request holds the whole history.
- R29 → E2E: no model configured, then `/model fake/m` and the kept prompt runs; a session held by another process gives the message and the old session still works.
- R30 → `task lint` (fuzz registry check) and `task fuzz` pass with the three targets.
- R31 → `task ci` passes on macOS and on both Linux CI jobs with the UI tests run, not skipped.

## Risks

- **Terminals that do not re-wrap on resize** (xterm, Linux console): after narrowing, the count in Design §3 is too high and some finished rows above the live region are erased from the screen. Mitigation: documented in `docs/ui.md`; the session log keeps the text.
- **Synchronized output is ignored by some terminals:** repaints may flicker. Mitigation: equal frames are skipped and frames are limited to 60 a second.
- **Width disagreements:** a terminal with other emoji rules may place the cursor differently. Mitigation: rows stay one column short, and every frame starts from column one.
- **A region that no longer fits after a resize:** a terminal moves its top rows into scrollback, where they cannot be erased, so a copy of them stays. Mitigation: the open reply block is limited to half the screen's rows.
- **Pty tests can be flaky on busy CI machines.** Mitigation: waits on content with 10 s deadlines; the 500 ms checks measure from the key write to the log record.
- **Prices go stale between releases.** Mitigation: `/cost` says that costs are estimates and from which date the prices are.
- **Binary growth:** tables for width, languages and prices. Mitigation: compact range tables; the size check runs per PR.
