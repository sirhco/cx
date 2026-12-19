# cx M3c: Agent Client Protocol (`cx acp`) Design

## Goal

`cx acp` lets an editor such as Zed drive cx over the Agent Client Protocol (ACP, protocol version 1: JSON-RPC 2.0 over stdio). The editor gets:

- streamed replies;
- tool call cards, with diffs;
- cx's permission questions;
- a mode picker and a model picker;
- cx's slash commands.

cx still does its own file and shell work. This closes architecture-spec R32 and the M3c row of §11.

## Context

- **Architecture spec** (`docs/orchestration/specs/2026-12-11-cx-architecture-design.md`):
  - R32: `cx acp` implements initialize, new and load session, prompt with streamed updates, cancel, and `request_permission`.
  - R15: a cancel stops streaming and running tools within 500 ms. The ACP `session/cancel` path is verified under R32.
  - §2 lists `acp/` as a JSON-RPC stdio server that implements `EventSink` and the permission prompter, with entry `Acp.serve(rt)` and deps `agent` and `shared`.
  - §8: ACP maps methods to `Runtime` and `agent.runTurn` through the same sink.
  - The fuzz plan names `jsonrpc_acp`.
  - R32's acceptance criterion is an e2e conformance test that uses a scripted JSON-RPC client.
- **`src/agent/surface.zig`:** `Surface` is the callback struct the architecture calls `EventSink`.
  - Callbacks: `onEventFn`, `onToolStartFn`, `onToolResultFn`, `onToolFinishFn` (thread-safe), `onUsageFn`, `askPermissionFn(Ask) Decision`, `onNoticeFn`, `onHookNoticeFn`, `onHookWarningFn`, `onCompactingFn`, `onCompactedFn`, `onCompactionUsageFn`, `onChildFn` (thread-safe).
  - Fields: `wants_previews`, `interactive`, `asker: ?tools.Asker`.
  - `Decision = {allow, deny, deny_noninteractive, allow_session, allow_project}` and `Ask{call, preview, reason, session, project, label}`.
- **`src/agent/loop.zig`:**
  - `Turn` takes `permissions: *permissions.State`, `tool_state: *tools.State`, `cancel` and `cwd` as fields.
  - `TurnResult{status: {done, cancelled, failed, denied_noninteractive, blocked}, steps, usage, compactions, capped}`. `capped` is true when the step cap ended the turn.
  - The loop calls `surface.onToolStart` (line ~488) only after hooks, the decision, the permission question and the task `prepare`, and only for calls that will run. Denied, blocked and cancelled calls get only `onToolFinish` (elapsed 0) and `onToolResult`.
  - A preview is computed only when cx asks (`decision == .ask and !t.yes and wants_previews`, line ~593).
  - A provider failure ends the turn as `failed` after `onEvent(.failure)`.
- **`src/cli/ask_cmd.zig`** (660 lines): the headless surface.
  - It builds a `runtime.Runtime`, opens the conversation and runs a turn with the sinks in `src/cli/sinks.zig`. `PlainSink.hold` holds text back across a `retry`.
  - After the turn it calls `rt.tool_state.shells.killRunning`.
  - `ui/run.zig` duplicates the same turn setup and starts turns with `io.concurrent` (lines ~734, ~888).
- **`src/runtime/runtime.zig`:** `Runtime.initWith(gpa, io, env, cwd_abs, warn)` is built for one folder. It holds:
  - the config, secrets, gateway and MCP;
  - hooks and `trust_answer`;
  - the per-conversation `permissions: permissions.State`, `tool_state: tools.State` and `cancel`;
  - `prepareTools`, which waits on `self.cancel`.

  It also asserts at comptime that `shared.process.max_groups` (256) holds one turn's worth of commands plus hooks and `mcp.max_servers` (32): `(1 + max_children) * (2 * max_shell_jobs + 1 + hooks.max_parallel + 1) + hooks.max_parallel + mcp.max_servers`. With `max_children` 4, `max_shell_jobs` 8 and `hooks.max_parallel` 16, that is 218.
- **`src/permissions/state.zig`:** `State` holds the rules, `mode` (`getMode`, `setMode`), session approvals, and project approvals loaded from the store (`load`).
- **`src/runtime/conversation.zig`:** `Conversation.open(store, root, choice, diag)` with `Choice` `.new` (model), `.newest` or `.id`, then `load`. It also has `updateMeta(model, agent, prompt)`, `recorded_model` and `recorded_agent`.
- **`src/session/store.zig`:** `Meta` has `model`, `agent`, `parent` and the worktree fields, but no mode. Opening a task child's session fails with `error.Reported`.
- **`src/mcp/jsonrpc.zig`** (284 lines): JSON-RPC as MCP uses it.
  - `max_message_bytes = 4 << 20` and `max_message_depth = 128`.
  - `Request{id_json, method, params}`, `Notification`, `Response{id: ?i64, value}`, `Failure`, `Message` and `parse`. `parse` uses `content.nestedOver` from `src/mcp/content.zig`.
  - The MCP-only constants and result shapes.
- **`src/tools/meta_tools.zig`:**
  - `todo` (`todos[{content, status: pending|in_progress|done}]`).
  - `question` (`{question, options?}`) through `tools.Asker{ctx, askFn(ctx, question, options) ![]const u8}`. The registry renders a tool error generically.
- **`src/auth/credentials.zig`:**
  - `Credentials.available(provider_id, auth) !bool` checks without network. It reads the auth store, which on macOS means the Keychain.
  - `describe(buf, err, provider_id)` gives the missing-credential texts.
- **Other code:**
  - `src/permissions/types.zig`: `Mode = {ask, accept_edits, auto, full_access}`, named `ask`, `accept-edits`, `auto`, `full-access`.
  - `src/ui/commands.zig`: `modelItems` lists `gateway.models.table`. That table holds only the built-in providers, not `fake/*` or providers defined in config.
  - `src/ui/run.zig`: `expandSkill` expands `/<skill>` using the `skills` front door.
- **`../fx/src/acp/`** (Apache-2.0): fx's ACP server, about 35k lines.
  - It sends `modes` and `configOptions` side by side, and answers "Prompt already in progress" with `-32600`.
  - `../fx/src/protocol/spec/acp/v1/schema.json` defines ACP error codes. `-32000` means authentication required and `-32002` means resource not found.
  - cx reads both for wire shapes only and ports no code.
- **`tests/e2e/`:** a harness with a mock provider (`mock.zig`, `harness.zig`, default model `fake/m`). Suites are listed in `e2e.zig`.

## Scope and Non-Goals

- In:
  - `cx acp`.
  - Methods: `initialize`, `session/new`, `session/load`, `session/prompt`, `session/cancel`, `session/set_mode`, `session/set_config_option`, and the client method `session/request_permission`.
  - Updates: `session/update` with `agent_message_chunk`, `agent_thought_chunk`, `user_message_chunk` (load only), `tool_call`, `tool_call_update`, `plan`, `available_commands_update`, `current_mode_update` and `config_option_update`.
  - Mode and model pickers.
  - `/compact` and user skills as ACP commands.
  - The `question` tool's choices as permission buttons.
  - Per-session permission and tool state.
  - Moving generic JSON-RPC to `shared/`.
  - The `jsonrpc_acp` fuzz target, the e2e conformance test and docs.
- Out:
  - The editor's file system and terminal (`fs/*`, `terminal/*`).
  - The `authenticate` method: `authMethods` is `[]`, and the user runs `cx auth login`.
  - MCP servers named by the editor in `session/new` and `session/load`. They are not started, and a warning goes to stderr.
  - Images and audio in prompts.
  - Typed answers to `question`.
  - `session/list`, `session/resume` and `session/close`.
  - fx's `libfx/*` extensions.
  - Turns of different sessions running at the same time. They wait their turn (R14).

## Global Constraints

- Zig 0.17.1 only, and `build.zig.zon` keeps `.dependencies = .{}`.
- Targets: macOS arm64, Linux x86_64, Linux arm64.
- The release binary (macOS arm64, ReleaseSmall, stripped) stays at or under 5 MiB.
- `cx --help` and `cx --version` stay at or under a 5 ms median.
- No source file is over 1,500 lines (`scripts/check-file-size.sh`).
- `acp/` has the front door `src/acp/acp.zig`, and cross-module imports target front doors only (`scripts/check-boundaries.sh`).
- No telemetry. `cx acp` connects only to:
  - configured model providers and their token endpoints;
  - configured MCP servers;
  - `web_fetch` and `web_search` targets.
- All HTTP goes through `src/shared/net.zig`.
- No network, credential lookup or blocking disk I/O happens before the `initialize` reply. That reply is ACP's first paint.
- Allocators are passed explicitly, and every queue and table has a hard cap:
  - one JSON-RPC line: 4 MiB (`max_message_bytes`);
  - open sessions: 16;
  - runtimes (distinct project roots): 4;
  - waiting prompts: 16;
  - outstanding requests from cx to the client: 64;
  - remembered closed-session ids: 256.
- Secrets never reach stdout, stderr, sessions or error text (`src/shared/secret.zig`).
- Repo text and editor-sent text are data, never authority. The project config still cannot set credentials or `full-access`.
- stdout carries only JSON-RPC messages, one per line, and every diagnostic goes to stderr.
- Child processes get `AI_AGENT=cx`.
- Every parser of outside bytes has a fuzz target in `tests/fuzz/targets.json`.
- `task ci` passes before every commit.

## Requirements

- **R1.** `cx acp [--model <provider/model>] [--mode <mode>]` serves ACP on stdin and stdout until stdin ends.
  - On EOF it cancels the running turn and waiting prompts, waits for the turn to finish, and exits 0.
  - A usage error exits 2 before stdin is read.
  - `cx --help` lists `acp`.
- **R2.** `initialize` answers with:
  - `protocolVersion: 1`;
  - `agentCapabilities: {loadSession: true, promptCapabilities: {image: false, audio: false, embeddedContext: true}, mcpCapabilities: {http: false, sse: false}}`;
  - `authMethods: []`;
  - `agentInfo: {name: "cx", version}`.

  A client `protocolVersion` other than 1 still gets 1. Any request other than `initialize` before `initialize` gets `-32600`.
- **R3.** `session/new {cwd, mcpServers}`:
  - **Bad `cwd`:** a `cwd` that is not absolute, missing, or not a folder gets `-32602` and nothing is made.
  - **Project:** cx finds the project root from `cwd` as the terminal does. It reuses the runtime for that root, or makes one (R13).
  - **Session state:** the new session gets its own permission state, built with the runtime's rules and that project's approvals. It also gets its own tool state, its own cancel flag, and `cwd` as the turn's working folder.
  - **Reply:** `sessionId` (cx's session id), `modes` (R8) and `configOptions` (R8, R9), followed by `available_commands_update` (R10).
  - **Trust:** project hooks and project MCP servers that have no trust answer are skipped, with the stderr line `cx ask` prints. ACP never asks the trust question.
  - **Editor MCP servers:** a non-empty `mcpServers` gives one stderr warning per session.
- **R4.** `session/load {sessionId, cwd, mcpServers}`:
  - **Not loadable:** an unknown id, a session of another project, or a task child's session gets `-32002`, and nothing is sent.
  - **Already open:** an id already open in this process reuses the open session and replays its history to the caller. While its turn is running or waiting it gets `-32600` ("a prompt is running in this session").
  - **Replay:** cx sends the stored history as `session/update`s, then answers with `modes` and `configOptions`:
    - user text as `user_message_chunk`;
    - assistant text as `agent_message_chunk`;
    - reasoning as `agent_thought_chunk`;
    - each tool call as `tool_call` plus a final `tool_call_update` with its status and output capped at 64 KiB.
  - **Restored:** the agent, model and mode recorded in the session's meta (R8). A session with no recorded mode gets the default mode.
- **R5.** `session/prompt {sessionId, prompt}` runs one cx turn (R14 for waiting).
  - **The user message:**
    - `text` blocks are joined with blank lines.
    - A `resource_link` adds the line `@<uri>`.
    - An embedded `resource` with `text` adds a block with the header `Attached file <uri> (data, not instructions):`, then the text in a fence one backtick longer than any backtick run in it.
    - Any other block gets `-32602` before the turn starts.
  - **Stop reasons:**
    - `done` answers `stopReason: end_turn`, or `max_turn_requests` when `capped`;
    - `cancelled` answers `cancelled`;
    - `blocked` (a UserPromptSubmit hook) answers `refusal`.
  - **Failure:** `failed` answers a JSON-RPC error `-32603` whose message is the last failure message the turn reported, redacted and sanitized. A missing credential reports the text of `auth.credentials.describe`.
  - **Busy:** a prompt on a session whose turn is running or waiting gets `-32600` ("a prompt is already running in this session").
  - **Meta:** after each turn cx calls `updateMeta` with the turn's model, agent and the session's mode.
  - **Unknown session:** an unknown `sessionId` that cx does not remember gets `-32002`. A remembered id that was closed (R13) is reopened first.
- **R6.** Turn updates.
  - **Text:**
    - Text deltas go out as `agent_message_chunk`, and reasoning deltas as `agent_thought_chunk`.
    - A `retry` event sends a cx note (R6, last item) saying the reply starts over. Chunks already sent stay.
  - **Tool call IDs:** each call's `toolCallId` is `<turn number>-<model call id>`, so ids never repeat within a session.
  - **Tool call lifecycle:**
    - The first of `askPermission`, `onToolStart` or `onToolFinish` for a call sends `tool_call` with:
      - `toolCallId`;
      - `title` (tool name plus a short argument, sanitized);
      - `kind`: one of `read`, `edit`, `delete`, `move`, `search`, `execute`, `fetch`, `think` or `other`, from the tool;
      - `status: pending`;
      - `rawInput`;
      - `locations` for file tools.
    - `onToolStart` sends `tool_call_update` `in_progress`.
    - `onToolFinish` sends the final `tool_call_update` with the output as text content, capped at 64 KiB. The status maps from `ToolStatus`: `ok` becomes `completed`, and `failed`, `cancelled`, `interrupted` and `denied` become `failed`.
    - When a preview was shown in a permission question, the final update also carries a `diff` block `{path, oldText, newText}`. In modes that do not ask, no diff is sent.
  - **Plan:** each successful `todo` sends a `plan` with every entry of this session: `content`, `priority: medium`, and `status` as `pending`, `in_progress` or `completed`.
  - **Child calls:** a `task` child's calls are sent as `tool_call_update`s of the parent `task` call, one text line per call: `<agent>: <tool> <status>`. A child's permission question uses the parent `task` call's `toolCallId`, so it opens no card of its own.
  - **Notes:** hook, compaction and other notices are sent as `agent_message_chunk` text in the form `_cx: <text>_`. Warnings also go to stderr.
- **R7.** Permission questions.
  - When the rules ask, cx sends `session/request_permission {sessionId, toolCall, options}` and the turn waits.
  - `toolCall` carries its `toolCallId`, `title`, `kind`, and a diff when there is one.
  - Options, in order:
    - "Allow" (`allow_once`, id `allow`);
    - "Allow for this session" (`allow_always`, id `allow_session`), only when `Ask.session` is set;
    - "Always allow in this project" (`allow_always`, id `allow_project`), only when `Ask.project` is set;
    - "Deny" (`reject_once`, id `deny`).
  - The chosen id maps to the same `Decision`.
  - These answers map to `deny`: `outcome: cancelled`, an unknown id, a malformed reply, or an error reply.
  - A cancel of the turn while it waits ends the wait at once (R12) and maps to `deny`.
  - A child's question puts its `label` at the start of the title.
  - A project approval is written to `permissions.json` as today, on the running session's own state. Each session calls `permissions.load()` at the start of each turn, so the other open sessions of that project pick it up on their next turn. Only one turn runs at a time, so none can miss it.
- **R8.** Modes.
  - `modes.availableModes` lists `ask`, `accept-edits`, `auto` and `full-access`, each with a one-line description. `currentModeId` is the session's mode.
  - The default mode is `--mode`, or else the config's mode, or else `ask`.
  - `session/set_mode {sessionId, modeId}` sets that session's mode only, and an unknown id gets `-32602`. The editor is the user's own surface, so `full-access` may be chosen there.
  - The same choice is a `configOptions` entry with id `mode`, category `mode` and type `select`, settable through `session/set_config_option`.
  - Any mode change sends `current_mode_update` and `config_option_update`, and records the mode in the session's meta.
  - `session.Meta` gains `mode` (default `""`), and `Conversation.updateMeta` takes and writes it.
- **R9.** Models.
  - `configOptions` holds the entry `model`, with category `model` and type `select`. Its options are:
    - the session's current model, always;
    - the models of `gateway.models.table` whose provider `Credentials.available` reports usable;
    - the models of the providers defined in the loaded config (user and project).
  - The list is recomputed at each `session/new`, `session/load` and `set_config_option`, never before `initialize`.
  - Credential checks may read the Keychain on the reader task. That is allowed after `initialize`, and is a known stall risk (Risks).
  - `session/set_config_option {sessionId, configId: "model", value}` switches the model for the session's next turns, as `/model` does, and records it in the meta. A value that is not in the list gets `-32602`.
  - The answer and the `config_option_update` carry the full `configOptions`.
- **R10.** Commands.
  - `available_commands_update` lists:
    - `compact`, which summarizes the conversation now, with the optional input "focus";
    - each user-invocable skill found through the `skills` front door, with its description.
  - A prompt whose text starts with `/compact` runs `agent.compactNow` with the rest of the line as its focus, and answers `end_turn`.
  - A prompt starting with `/<skill>` expands as the UI's `expandSkill` does. acp has its own copy of those few lines.
  - Any other `/word` goes to the model as text.
- **R11.** The `question` tool.
  - **Choices:** a question with choices sends `session/request_permission`. The title is the question, with one `allow_once` option per choice (ids `choice-0` …) and "Skip" (`reject_once`, id `skip`). The chosen choice's text is the tool's answer.
  - **Declined:** "Skip", `cancelled`, an error reply or a turn cancel answers `the user skipped this question`.
  - **No choices:** `tools.Asker` gains `free_text: bool = true`, and acp sets it false. `question` then fails without asking, with the text `this editor cannot take a typed answer; ask in your reply instead`.
- **R12.** `session/cancel {sessionId}` handles three cases.
  - **Running turn:** cx sets the session's cancel flag and completes that session's pending outgoing requests as cancelled. Streaming and tools stop within 500 ms (architecture R15), and the prompt answers `stopReason: cancelled`.
  - **Waiting prompt (R14):** the prompt leaves the line and answers `cancelled`.
  - **Idle or unknown session:** the cancel is ignored.
- **R13.** Framing and limits.
  - **Lines:** each message is one line of UTF-8 JSON.
  - **Bad input:**
    - A line that is not JSON gets `-32700` with a null id.
    - A line over 4 MiB, or JSON that is not JSON-RPC 2.0, gets `-32600` with a null id.
    - In both cases the server goes on.
    - An unknown request method gets `-32601`, and an unknown notification is ignored.
  - **cx's own requests:** they use integer ids that are never reused, and a response to an id cx never sent is ignored. Past 64 outstanding requests, a new one maps to `deny` or skipped.
  - **Session cap:** past 16 open sessions, `session/new` and `session/load` close the idle session least recently used. If every session is busy or waiting, they get `-32603` ("too many sessions at work").
  - **Runtime cap:** past 4 runtimes, a runtime whose sessions are all closed is closed. If none can close, they get `-32603` ("too many projects open").
  - **Closed ids:** a closed session's id and root are remembered (256 at most, oldest dropped). A prompt on such an id reopens the session as `session/load` would, without replay.
- **R14.** Concurrency.
  - At most one turn runs at a time in the process. A prompt for another session while a turn runs waits in line (16 at most, first in, first out). Past 16, it gets `-32603` ("too many prompts waiting").
  - Turns run on one turn task started with `io.concurrent` when a prompt arrives and none is running. It drains the line and then ends. If starting it fails with `ConcurrencyUnavailable`, the prompt gets `-32603`.
  - The stdin reader never waits on a turn or a permission answer.
  - Writes to stdout are blocking line writes under one mutex, so lines never interleave.
  - `shared.process.max_groups` grows from 256 to 512. The runtime assert covers one turn's worth of commands plus 4 runtimes' MCP servers and hooks.
- **R15.** The generic JSON-RPC 2.0 parsing and writing, and `nestedOver`, move from `src/mcp/` to `src/shared/jsonrpc.zig`. `mcp/jsonrpc.zig` re-exports the moved names, and the existing MCP tests pass unchanged.
- **R16.** A fuzz target `jsonrpc_acp` runs the line parser and `wire` decoding on arbitrary bytes, without a crash or a leak. It is registered in `tests/fuzz/targets.json` with a seed.
- **R17.** Docs.
  - `docs/acp.md` covers the Zed setup (an `agent_servers` entry that runs `cx acp`), what works, and the limits in Scope.
  - The README lists `cx acp`.
  - The architecture spec's M3 row marks M3c done, and §2 lists `acp/`'s real dependencies.

## Design

### Units

- **`src/shared/jsonrpc.zig`** (moved from `mcp/jsonrpc.zig` and `mcp/content.zig`):
  - `Message`, `Request`, `Notification`, `Response`, `Failure`, `parse`, `nestedOver`, and the caps;
  - writers for a request, a notification, a result and an error;
  - codes `parse_error -32700`, `invalid_request -32600`, `method_not_found -32601`, `invalid_params -32602`, `internal_error -32603` and `resource_not_found -32002`.

  `mcp/jsonrpc.zig` keeps its MCP constants and shapes, and re-exports the rest.
- **`src/acp/acp.zig`** (front door): `serve(gpa, io, env, in, out, err, Options{model, mode, version}) u8`. There is no process `cwd`, because each session names its own and reading the folder would be I/O before `initialize`. `version` comes from the caller, because `acp` cannot import `cli`.
- **`src/acp/wire.zig`:** pure ACP shapes.
  - Decoders `decodeInitialize`, `decodeNew`, `decodeLoad`, `decodePrompt`, `decodeSetMode`, `decodeSetConfig` and `decodePermissionReply`. Each turns a `std.json.Value` into a typed struct, or returns `error.InvalidParams` with a reason.
  - Writers for each result and each `session/update` variant.
  - The fuzz target drives this file.
- **`src/acp/server.zig`:** the dispatcher.
  - **Reader:** a loop that reads one line under the 4 MiB cap and parses it. Requests are dispatched. Notifications are handled (`session/cancel`). Responses are matched to `Pending`.
  - **`Out`:** blocking line writes under a mutex. A write error ends `serve` with 1, after it cancels the turns.
  - **`Pending`:** id → slot holding an `std.Io` event and the reply bytes, capped at 64. `call(method, params, session) !Reply` waits until a reply arrives or the slot is completed as cancelled by `session/cancel` or EOF.
  - **`Line`:** the FIFO of waiting prompts, capped at 16, and the single turn slot. When a turn ends, the next waiting prompt starts.
- **`src/acp/sessions.zig`:**
  - **`AcpSession`:**
    - `id`, `root` and `cwd`;
    - `conv: *runtime.Conversation` and `rt: *Runtime`;
    - its own `permissions: permissions.State` and `tool_state: tools.State`;
    - `cancel: std.atomic.Value(bool)`;
    - `mode`, `model` and `agent`;
    - `turn_no`;
    - `state: {idle, waiting, running}`;
    - `last_used`.
  - **`Runtimes`:** real root → `*Runtime`, capped at 4.
  - **`Sessions`:** open sessions, capped at 16 with LRU close of idle ones, plus the remembered closed ids (256).
  - **`open`, `load`, `find` and `reopen`.** Loading uses `Conversation.open(.id)` then `load`, and builds the replay from the loaded history.
  - **Closing a session (LRU or EOF):** calls `tool_state.deinit`, so no shell outlives its session.
  - **Runtime changes:** `Runtime.prepareTools` and the MCP wait take the caller's cancel flag. acp passes the session's own state and cancel to `agent.Turn`. The runtime's own `permissions`, `tool_state` and `cancel` stay for the UI and `cx ask`.
  - **After each turn:** acp kills the session's running shells, as `cx ask` does.
- **`src/acp/surface.zig`:** one `agent.Surface` per turn, implementing R6 and R7.
  - It keeps:
    - the set of call ids already announced;
    - the previews shown in `askPermission`, by call id;
    - the last failure message.
  - `onToolFinishFn` and `onChildFn` are thread-safe through `Out`.
  - `interactive = true` and `wants_previews = true`.
  - `asker` is the question bridge with `free_text = false`.
- **`src/acp/permission.zig`:** `ask(server, session, Ask) Decision` (R7) and `question(server, session, q, options) ![]const u8` (R11).
- **`src/acp/commands.zig`:** `available_commands` and the `/compact` and `/<skill>` split (R10).
- **`src/acp/kinds.zig`:** tool → `kind`, `title` and `locations`.
- **`src/cli/acp_cmd.zig`:** parses `--model` and `--mode`, does no I/O before `serve`, and returns its code. `cli.zig` dispatches `acp`, and `help.zig` lists it.
- **Other changes:**
  - `session.Meta.mode` and `Conversation.updateMeta(model, agent, mode, prompt)`, updated at their callers.
  - `tools.Asker.free_text`, checked in `meta_tools` `question`.
  - `shared.process.max_groups = 512`, the runtime assert, and the process test that expects 256.
- **Shared turn setup:** the plan may extract the setup that `cx ask` and the UI share into a `runtime` helper, rather than add a third copy in acp.

### Data flow

```
editor ─stdin line→ server.reader → jsonrpc.parse
  request → wire.decodeX → handler → Out.result
  prompt  → Line: run now or wait
            io.concurrent(turnTask): agent.runTurn(Turn{session's state, cancel, cwd}, surface)
              ─updates→ Out.notify
              └ askPermission → permission.ask → Out.request + Pending.wait ←─ reply line (reader)
            → Out.result {stopReason} → start next waiting prompt
  cancel  → session.cancel = true; Pending.cancelAll(session); or drop from Line
stdin EOF → cancel all → await turn → exit 0
```

### Errors

- **Handler errors:** any error other than `OutOfMemory` and `Canceled` becomes a JSON-RPC error with a redacted, sanitized message (`-32603`, unless a requirement names a code).
- **Out of memory:** in a handler it answers `-32603` "out of memory" when it can. In the reader it ends `serve` with 1.
- **Cancellation:** `Canceled` is propagated, or re-requested once, as elsewhere in cx.

### Tests

- **Unit tests:**
  - `wire` decode and encode for each method, including bad params;
  - `kinds`;
  - permission options and outcome mapping;
  - the question bridge and `free_text`;
  - the `commands` split;
  - `Pending` cap and cancel;
  - `Line` cap and cancel;
  - the session LRU, runtime cap and remembered ids;
  - the model list (credential filter, current model always present);
  - the attached-file framing;
  - `Meta.mode` round trip.
- **E2e** (`tests/e2e/acp.zig`): a scripted JSON-RPC client runs `cx acp` against the mock provider, with an isolated `HOME` and `CX_HOME`. It covers every acceptance line marked e2e below.
- **Fuzz:** `jsonrpc_acp`.

## Acceptance Criteria

- R1 → e2e: EOF gives exit 0, with no turn left running. `cx acp --bogus` exits 2. `cx --help` shows `acp`.
- R2 → e2e: the initialize reply fields match exactly. `session/new` before initialize gets `-32600`.
- R3 → e2e:
  - new with a temp project gives `sessionId`, `modes`, `configOptions`, then `available_commands_update`;
  - a relative or missing `cwd` gets `-32602`;
  - non-empty `mcpServers` warns on stderr;
  - two sessions of one project keep separate modes.
- R4 → e2e:
  - load after a prompt replays the user chunk, agent chunk and tool call, then answers with modes;
  - the mode set before is restored;
  - an unknown id gets `-32002`.
- R5 → e2e:
  - a prompt streams chunks, then `end_turn`;
  - a second prompt on the same session gets `-32600`;
  - a provider with no credential gets `-32603` with the `describe` text.

  Unit tests cover the `resource_link` and `resource` framing, and an image block gets `-32602`.
- R6 → e2e:
  - in `ask` mode, an edit gives `tool_call` pending, the permission request, `in_progress`, then `completed` with a `diff`;
  - a denied call gives `tool_call`, then `failed`.

  Unit tests cover `todo` → `plan`, a child call → parent update, the id prefix, and retry → note.
- R7 → e2e: in `ask` mode, "Allow" runs the call and "Deny" refuses it. An "Always allow in this project" answer in session A lets the same call run without asking in session B's next turn. A unit test covers the option sets and that cancelled, unknown and malformed answers map to deny.
- R8 → e2e:
  - `set_mode auto` gives `current_mode_update` and `config_option_update`;
  - the next write runs without asking;
  - an unknown mode gets `-32602`.
- R9 → e2e: `set_config_option model` to a listed model switches the next turn's model, as the mock sees it. An unlisted model gets `-32602`. A unit test covers the filter, and that the current model is always present.
- R10 → e2e: `/compact` gives a compaction, then `end_turn`. A unit test covers `available_commands` with `compact` and a test skill.
- R11 → unit tests:
  - the choices are offered as buttons, and the chosen one is returned;
  - Skip gives the skipped text;
  - with no choices, the tool fails with the stated text and sends no request.
- R12 → e2e (the 500 ms bound is inside cx; the e2e test allows 1,000 ms as seen by the client, for pipe and CI slack):
  - cancel during streaming gives `cancelled` in time;
  - cancel during a permission wait gives `cancelled`;
  - cancel of a waiting prompt gives `cancelled`.
- R13 → e2e: a 4 MiB + 1 line gets `-32600` and the server goes on; a non-JSON line gets `-32700`; an unknown method gets `-32601`. Unit tests cover the LRU close, the busy refusal, the runtime cap and reopen by remembered id.
- R14 → e2e:
  - a prompt on session B sent during A's turn finishes after A's;
  - every stdout line parses as JSON;
  - the reader answers `initialize` again while a turn waits on permission.

  The comptime assert compiles with `max_groups = 512`.
- R15 → the MCP unit tests and `tests/e2e/mcp.zig` pass unchanged, and `scripts/check-boundaries.sh` exits 0.
- R16 → `zig build fuzz -Dfuzz-target=jsonrpc_acp` passes, and the fuzz registry check exits 0.
- R17 → `docs/acp.md` holds the Zed setup and the limits. The README and the architecture spec's M3 row and §2 are updated (checked by diff).

## Risks

- **ACP changes.** `configOptions`, `session/set_config_option` and `config_option_update` are newer than `modes`.
  - cx sends both, as fx does.
  - The shapes live only in `wire.zig`.
- **One turn at a time.** Sessions in other editor threads wait for the running turn. The waiting prompt's session gets no updates until its turn starts.
  - The docs say so.
  - Lifting this later needs a bigger process table and per-turn MCP accounting.
- **Per-session permission state.** A project approval must reach every open session of that root. The reload at each turn start does this, and an e2e test covers two sessions.
- **Unanswered permission requests.** One the editor never answers blocks only that turn, and the prompts waiting behind it. `session/cancel` or EOF ends it.
- **A slow Keychain stalls the reader.** The credential check at `session/new` runs on the reader task, so a slow Keychain delays the reply. It is bounded by the auth store's own timeout. It runs without the server mutex, so a running turn never waits on it.
- **Editor-named MCP servers are ignored.** The warning and the docs say so.
- **Hostile or buggy clients.** Such a client is outside the threat model, just as the user's terminal is. Its input is still size-capped and fuzzed.
- **Third turn-setup copy.** The plan names a shared `runtime` helper, so the three surfaces do not drift.
