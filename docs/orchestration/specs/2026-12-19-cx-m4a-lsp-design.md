# cx M4a: Language-Server Diagnostics After Edits Design

## Goal

After `edit`, `write` or `apply_patch` changes a file, cx gives the new text to the file's language server and appends the errors that server reports, for that file and up to 5 others, to the tool result. The model sees its compile errors without a separate build step. Language servers start only in projects the user trusts, because a server runs the project's code. This closes architecture-spec R37 and the LSP half of the M4 row of §11.

## Context

- **Architecture spec** (`docs/orchestration/specs/2026-12-11-cx-architecture-design.md`):
  - R37: after `edit`, `write` or `apply_patch` on a file whose language server (rust-analyzer, gopls, typescript-language-server, pyright, zls, clangd) is on `PATH`, cx waits up to 3 s for diagnostics and appends any errors to the tool result. Its acceptance criterion is an e2e test that writes a Zig file with a type error with zls on `PATH`, and finds the diagnostic in the tool result.
  - R41: project config cannot set credentials; project hooks need a trust prompt. R42: no outbound connection beyond the listed destinations.
  - §2 lists `lsp/` as "Lazy LSP clients, incremental sync, diagnostics wait", entry `Lsp.diagnosticsAfterEdit(path, 3s)`, depending on `shared`. `runtime/` holds it.
  - §9 names the M4 fuzz target `lsp_messages`. §11's M4 row is "LSP diagnostics, workflows" (R37, R39).
  - Where this spec and the architecture spec differ, this spec governs: full-text sync instead of incremental, `lsp` depends on `shared` and `config` (as `mcp` does), the entry is `lsp.Manager.afterWrite`, and the fuzz target is `lsp_frames` (with `lsp_config`).
- **Tools** (`src/tools/`):
  - `tool.zig`: `Context` (fields `gpa`, `io`, `arena`, `env`, `root`, `cfg`, `session`, `reads`, `cancel: *const std.atomic.Value(bool)`, `mcp`, `offered`, `spawner`, `task_canceled`, `arg_error` …), `Output{text, status}`. `Asker` and `Spawner` are the existing pattern of a callback struct that lets a tool reach something `tools` does not import.
  - `file_tools.zig` (585 lines): `runWrite` (`planWrite`, `writeFileAtomic`, `ctx.reads.record`, then `"wrote {d} bytes to {s}"`) and `runEdit` (`planEdit`, `writeFileAtomic`, `ctx.reads.record`, then `"edited {s} ({t}, {d} replacement(s))"`). `resolve(ctx, path)` gives the lexical absolute path.
  - `patch.zig` (1,238 lines): `runApplyPatch` plans every `Step` (`op` add, delete or update with optional `move_to`; `abs`, `abs_dest`, `content`), writes them in order, and builds one summary line per step. A failed write returns `stopped(…)` with a failed status.
  - `edit_apply.zig`: the fuzzy edit strategies; unchanged here.
  - `registry.zig` `Registry.execute`: runs the tool with Io cancellation unblocked, maps `error.Canceled` to the `[cancelled]` result, and caps the text with `capOutput` (`tool_output.max_bytes`, blob handle past it). A tool that caught `error.Canceled` and still returns a result sets `ctx.task_canceled`.
  - `read_tracker.zig`: `max_file_bytes = 10 << 20`.
- **Agent and turn setup:**
  - `src/agent/loop.zig`: `Turn` holds `cancel`, `root`, `mcp`, `spawner` …; the tool `Context` is built from the turn at line ~640.
  - `src/runtime/turn_rig.zig` `TurnRig.init` builds the `Turn` for `cx ask` and `cx acp`. `src/ui/run.zig` `turnFor` (~line 845) builds the UI's. `src/subagent/runner.zig` (~line 345) builds a child's from its parent's, with `root` the worktree folder for a worktree task.
  - `src/agent/surface.zig` `Surface.onNotice`: lines for the user that are not for the model.
- **Trust** (`src/hooks/`):
  - `fingerprint.zig` `fingerprint(list, servers) [64]u8`: SHA-256 of `version_tag` ("cx trust 2: hooks and MCP servers"), then the hook list, then the enabled project MCP servers, each string length-prefixed. M3a R6 added the servers.
  - `hooks.zig` `Hooks{user, project, servers, print, runs_project}`; `init` computes `print`; `hasProject()` is "hooks or enabled project servers"; `projectRuns`/`setProjectRuns` under a mutex.
  - `trust.zig`: `~/.cx/trusted.json`, `{"hooks": <fingerprint>, "answer", "at"}` per real project root; `lookup`, `store`.
  - `src/runtime/runtime.zig`: `Runtime.initWith` loads config and permissions, builds `Hooks.init(user_hooks, project_hooks, project_mcp, false)`, and reads the stored answer only when `hasProject()`; `trust_answer: ?bool`. `skippedLine(buf, hooks, servers)` words the "skipped" warning. `startMcp` computes a user server's `PATH` with `shared.paths.programPath(…, real_root, worktreeMain…)`. A comptime assert keeps `shared.process.max_groups` (512) above one turn's groups plus `max_runtimes * (hooks.max_parallel + mcp.max_servers)`.
  - `src/ui/run.zig` `finishLoading` calls `app.askTrust(rt.hooks.project, rt.hooks.servers)` when `hasProject()` and there is no answer; `trust(yes)` sets `runs_project`, calls `rt.mcp.setProjectTrusted(yes)` and stores the answer. `src/ui/extension_commands.zig`: `trust_title` ("Trust this project's hooks and MCP servers?"), `trust_intro`, `trustText` (hooks then servers, `max_listed = 10`, `max_line_bytes = 200`, then "+N more" and `full_commands_text`), `HookView.has_servers`.
  - `src/cli/ask_cmd.zig` (~line 228): `setProjectRuns(a.trust_project or rt.trust_answer == true)`, then `skippedLine` as a warning when the project's things do not run. `src/acp/sessions.zig` `startProject` (~line 291): only a stored "yes".
- **Child processes** (`src/shared/process.zig`, `src/mcp/stdio.zig`):
  - `Command.spawn` starts a child that leads its own process group, registered in a 512-slot table that signal handlers end (`endNow`, `killAll`).
  - `mcp/stdio.zig` `Stdio`: one task reads stdout, one keeps stderr, one waits for the exit; `send` under a write mutex; `shutdown` closes stdin, waits `exit_wait_ms` (500), then kills the group. `AI_AGENT=cx` is put last into the child's environment. `resolveCommand(a, io, name, dir, path_value)` finds a runnable regular file (a name with `/` against `dir`, else through `PATH`).
  - `shared/paths.zig` `programPath(arena, io, path_value, real_root, excluded)`: the `PATH` entries that are absolute, resolve, and are not inside the project (or a linked worktree's main folder).
- **JSON-RPC** (`src/shared/jsonrpc.zig`): `parse(a, bytes)` (4 MiB cap `max_message_bytes`, 128 levels), `request`, `notification`, `response`, error writers and codes. MCP and ACP share it.
- **Config** (`src/config/`): `load.zig` (1,188 lines) merges the user's layers (`~/.cx/config.jsonc`, `CX_CONFIG_CONTENT`) and the project's (`cx.jsonc`, `.cx/config.jsonc`, root down to cwd); `mcp_rules.zig` `takeUser` (an invalid entry is a config error naming the file) and `takeProject` (skipped with a warning) take their key out of each layer; `types.zig` `Config` has schema-only fields (`hooks`, `mcp`, `agent`); `schema.zig` `writeTypeBody` derives the draft-07 schema from the types, with `schema_more` text per field; `keys.zig` takes the known top-level keys from `Config`'s fields; `task schema` regenerates `schema/config.json`, and `task ci` checks it is current.
- **Framing text as data:** `src/agent/prompt.zig` has private `writeAttr` (escapes `"`, `&`, `<`, `>`, control bytes as `?`) and `writeDefused` (writes the `<` of a closing tag as `&lt;`); `lsp` cannot import `agent`, so `report.zig` repeats the rules itself (R23). `shared/sanitize.zig` `line` (controls and reordering characters removed, line breaks and tabs as spaces).
- **Tests:**
  - `build.zig` builds `tests/fake_mcp/fake_mcp.zig` for tests only and hands its path to test modules through the options module `mcp_test_options` (`fake_mcp_path`; empty in the exe).
  - `tests/e2e/harness.zig` `Project{repo, home, bin, env, …}` runs the built binary against the fake provider (`run`, `fakeLog`, `writeFile`).
  - `tests/fuzz/targets.json` registers 43 targets, each with `tests/fuzz/corpus/<name>/`; `scripts/check-fuzz-registry.py` checks them.
- **Otto** (`../otto/docs/reference/tools.md`, `../otto/docs/reference/config.md` `lsp`, `../otto/docs/superpowers/plans/2026-07-02-phase9-lsp.md`): the `<diagnostics file="…">` block (errors only, severity 1; `ERROR [line+1:col+1] message`; at most 20 per file, then `\n... and N more`), the headings "LSP errors detected in this file, please fix:" and "LSP errors detected in other files:", up to 5 other files, full-text sync, push diagnostics only, a 150 ms debounce after a fresh push, and `lsp: false | {name: {command, extensions, disabled}}`. cx reads otto for behavior and ports no code.

## Scope and Non-Goals

- In:
  - the `lsp` module: Content-Length framing over a child's stdio, one client per (server, root), the manager;
  - six built-in servers, found on `PATH` outside the project;
  - the `lsp` config key and its schema;
  - language servers in the project trust question and fingerprint, `cx ask --trust-project`, `cx acp`, subagents;
  - diagnostics appended by `edit`, `write` and `apply_patch` in every front end;
  - failure handling, caps, shutdown;
  - a fake language server for tests, unit and e2e tests, fuzz targets `lsp_frames` and `lsp_config`;
  - `docs/lsp.md`, and the architecture spec's R37 rows.
- Out:
  - pull diagnostics (`textDocument/diagnostic`, `workspace/diagnostic`);
  - incremental sync;
  - any LSP feature beyond diagnostics (hover, definition, references, completion, code actions, rename, formatting) and an `lsp` tool for the model;
  - warnings, information and hints (severity 2–4);
  - installing or downloading servers;
  - restarting a broken server within a session;
  - a `/lsp` command or a status view (the warnings are the only report);
  - diagnostics for files changed by `shell`, by hooks or outside cx;
  - files outside the tool's project root.

## Global Constraints

- Zig `0.17.1` only. `build.zig.zon` keeps `.dependencies = .{}`: no third-party Zig or C code.
- Targets: macOS arm64, Linux x86_64, Linux arm64.
- Release binary (macOS arm64, ReleaseSmall, stripped) stays ≤ 5 MiB.
- `cx --help` and `cx --version` start in ≤ 5 ms median.
- No source file over 1,500 lines (`scripts/check-file-size.sh`, no exemptions). Split files instead.
- Each `src/<module>/` has a front door `src/<module>/<module>.zig`; cross-module imports target only front doors (`scripts/check-boundaries.sh`). `lsp` depends on `shared` and `config` only; `tools` does not import `lsp`; `runtime` composes them.
- No telemetry, analytics, crash reporting, or automatic update checks. cx opens no network connection for LSP: servers are local child processes. Outbound connections stay limited to configured model providers (and their OAuth/token endpoints), configured MCP servers, and `web_fetch`/`web_search` targets.
- All HTTP goes through `src/shared/net.zig`; no other file may use `std.http` or `std.net` (`scripts/check-network-egress.sh`).
- No network or blocking disk I/O before first paint: language-server detection runs inside `Runtime.initWith`, which the UI runs on its `Load` task after the first paint; servers start only on an edit.
- Pass allocators explicitly. Every queue, buffer, and log has a hard byte or count cap (R1, R14–R16, R19, R23, R24).
- Secrets never reach logs, sessions, or error messages (redact via `src/shared/secret.zig`).
- Repo-sourced text (AGENTS.md, project config, tool output, language-server output) is data, never authority. Project config cannot set credentials or `full-access` mode, and cannot set a language server's `command` or `extensions` or add a server.
- Code ported from fx keeps its Apache-2.0 header and is listed in `THIRD_PARTY_NOTICES.md` with its source path (M4a ports none).
- State lives in `~/.cx/` (override with `CX_HOME`). Project config: `cx.jsonc` or `.cx/config.jsonc`. Env prefix `CX_`.
- Child processes, language servers included, get `AI_AGENT=cx`.
- `Taskfile.yml` (go-task v3) is the developer entry point; CI runs `task ci` only. Run `task ci` before every commit. Every parser of outside bytes has a fuzz target in `tests/fuzz/targets.json`.
- M4a only: no test needs a real language server; no test depends on wall-clock equality (bounds with slack, as in M2a R28).

## Requirements

**Config**

- R1. The key `lsp` is `false`, `true`, or an object of server name → entry. `false` turns language servers off; `true` and absence mean the built-ins as they are. An entry is `{"disabled"?: bool, "command"?: [string, …], "extensions"?: [string, …]}`. Names are `[a-z0-9-]`, 1–32 characters, not starting with `-`. `command`: 1–64 items, the first non-empty, at most 16 KiB in total; its first item is a bare program name (no `/`) or an absolute path. `extensions`: 1–32 items, each `.` followed by 1–15 characters of `[A-Za-z0-9_+-]`. Any other key, a wrong type or a value out of range makes the entry invalid. At most 32 servers in total, built-ins included.
- R2. In the user's layers (`~/.cx/config.jsonc`, then `CX_CONFIG_CONTENT`), later layers win field by field: an entry for a built-in name replaces that server's `command`, `extensions` or `disabled` (each list whole); an entry with a new name adds a server, and then needs `command` and `extensions`; `disabled: false` turns a server back on. An invalid entry, a new server without `command` or `extensions`, or a 33rd server is a config error naming the file and the server. `false` in a user layer turns every server off; a later user layer's `true` or object turns them on again.
- R3. In the project's layers, only `"lsp": false` and `{"<name>": {"disabled": true}}` count. Each other thing a project layer says under `lsp` (`command`, `extensions`, `disabled: false`, a name that is not a known server, `true`, an invalid entry) is ignored with one warning per entry, naming the file and the server: `lsp.<name> in <file> is ignored: a project can only turn a language server off`. A project never stops cx from starting through `lsp`.
- R4. The built-in servers, in this order (the order a file's extension is matched in):

  | Name | Command | Extensions | Workspace markers | Markers |
  |---|---|---|---|---|
  | `rust-analyzer` | `rust-analyzer` | `.rs` | `Cargo.lock` | `Cargo.toml` |
  | `gopls` | `gopls` | `.go` | `go.work` | `go.mod` |
  | `typescript-language-server` | `typescript-language-server --stdio` | `.ts` `.tsx` `.mts` `.cts` `.js` `.jsx` `.mjs` `.cjs` | `package-lock.json`, `pnpm-lock.yaml`, `yarn.lock`, `bun.lockb`, `bun.lock` | `package.json`, `tsconfig.json` |
  | `pyright` | `pyright-langserver --stdio` | `.py` `.pyi` | none | `pyproject.toml` |
  | `zls` | `zls` | `.zig` `.zon` | `build.zig` | `build.zig` |
  | `clangd` | `clangd` | `.c` `.h` `.cc` `.cpp` `.cxx` `.hpp` `.hh` `.hxx` | `compile_commands.json` | `compile_commands.json` |

  A server's markers, for detection (R6), are both columns; its root (R12) is chosen by workspace markers first. User-added servers follow, in config order, and have no markers. A file goes to the first enabled, listed (R6) server whose extensions hold the file's extension (compared case-sensitively); a file matches at most one server.
- R5. The schema (`schema/config.json`, `task schema`) has `lsp` as `anyOf` boolean or an object of at most 32 entries with the entry's keys and limits, and `task ci`'s schema check passes.

**Detection and trust**

- R6. When the runtime is built (after the first paint in the UI), unless `lsp` is `false`, cx lists the project's language servers. A built-in server is listed when it is enabled, one of its markers (either column of R4) is a regular file in the project root itself, and its command's first item resolves. Folders below the root are not looked at, so the list, and the trust fingerprint, never depend on the cwd; a repository whose markers sit only in member folders (`services/api/go.mod`, nothing at the root) lists no server and gets no diagnostics. A user-added server is listed when it is enabled and its first item resolves. A bare name resolves through the `PATH` entries that `shared.paths.programPath` keeps (absolute, resolving, not inside the project nor a linked worktree's main folder), to a runnable regular file; an absolute path must be a runnable regular file. Each listed server gives one line `LSP <name>: <resolved path> <other command items, space-joined>`, with the path as found on `PATH` (symlinks not resolved). Only a listed server ever starts.
- R7. The trust fingerprint covers the lines of R6: after M3a's servers, when there is at least one line, the count of lines and each line in list order, length-prefixed. The version tag stays `cx trust 2: hooks and MCP servers`, so a project with no listed server keeps its stored answer, and gaining or losing a listed server or a changed path or command asks again. `Hooks.hasProject()` is true when the project has hooks, enabled project MCP servers, or listed language servers; a project with only language servers is asked once.
- R8. In the UI, the trust question is titled "Trust this project's hooks, MCP servers and language servers?", its intro says "This project has hooks, MCP servers or language servers: programs that cx runs by itself.", and it lists hooks, then MCP servers, then the lines of R6, at most 10 items together (`max_listed`), then "+N more", then "Full list: /hooks and /mcp". `/hooks` lists the lines too, under "language servers (they start on edits):" or "language servers (not trusted: they do not start):", and offers the trust choice when the project has any of the three.
- R9. Language servers start only while the trust answer for the current fingerprint is "yes" (`Hooks.projectRuns`). In the UI that is the stored or given answer. `cx ask` uses the stored "yes" or `--trust-project` (which stores nothing), and `skippedLine` counts them: `<H> project hook<s>, <M> project MCP server<s> and <L> language server<s> skipped: this project is not trusted; answer the question in cx, or pass --trust-project`, each part with a count of 0 left out, and the parts joined by ", " and " and ". `cx acp` uses only a stored "yes". A subagent's edits use the trust state of the runtime it runs in (its parent's), so `--trust-project` covers the children of that `cx ask` run. This is how project hooks already behave for children (a child shares its parent's `Hooks` and their `runs_project`), and it is what the approved design's "stored yes only" means: a child never asks.
- R10. In a project that is not trusted, the first edit, write or patch of a file that a listed server would take gives one warning, once per runtime: `language server <name> not started: this project is not trusted; answer the trust question in cx (/hooks), or pass --trust-project to cx ask`. Nothing more is said for later edits. The tool result is unchanged.
- R11. "Trust" given in the UI lets servers start from the next edit. "Don't trust" (through `/hooks` or `/mcp`) shuts down every running language server at once, as R20 does, without warnings.

**Servers**

- R12. A server runs as its resolved path and the other command items, in its own process group, with cx's environment unchanged and then `AI_AGENT=cx`, and stdin and stdout as pipes; its stderr goes to `/dev/null`. Its folder, and its `rootUri`, is the server's root, found by walking up from the edited file's folder to the tool's project root (`Context.root`, a worktree child's worktree folder) inclusive: the nearest folder holding one of its workspace markers (R4); if there is none, the nearest folder holding one of its plain markers; for a user-added server, or when neither is found, the project root. So a Cargo workspace, a Go workspace or a JavaScript monorepo with a lockfile at its top gets one server for all its members. A file outside `Context.root` gets no diagnostics and starts nothing.
- R13. A server starts on the first write of a file it takes, for that (server, root). cx sends `initialize` with `processId` (cx's pid), `clientInfo {name: "cx", version}`, `rootUri`, `rootPath`, `workspaceFolders [{uri, name: <root folder's base name>}]` and capabilities `{textDocument: {synchronization: {didSave: true}, publishDiagnostics: {versionSupport: true}}, workspace: {configuration: true, workspaceFolders: true}, window: {workDoneProgress: false}}`; on its result cx sends `initialized` `{}` and the server is ready. A server that has not answered `initialize` within 30 s is broken (R17). Requests from the server are answered: `workspace/configuration` with an array of `null`, one per item; `workspace/workspaceFolders` with the root's folder; `client/registerCapability`, `client/unregisterCapability` and `window/workDoneProgress/create` with `null`; any other with error `-32601`. Notifications other than `textDocument/publishDiagnostics` are ignored.
- R14. Messages are framed as `Content-Length: N\r\n` (other headers ignored, names case-insensitive, lines ended by `\r\n` or `\n`), a blank line, then N bytes of JSON-RPC 2.0. The header block is at most 4 KiB; N is 1 to 16 MiB; the body is parsed by `shared.jsonrpc` with a 16 MiB limit. A header block without a valid `Content-Length`, one over 4 KiB, N out of range, or a body that is not a JSON-RPC message is unreadable output (R17). Messages cx sends are framed the same way and are at most 16 MiB: a file whose message would be larger gets no diagnostics.
- R15. Sync is full text. The first time a server is given a file, cx sends `textDocument/didOpen` (`languageId` from the extension: `.rs` rust, `.go` go, `.ts` `.mts` `.cts` typescript, `.tsx` typescriptreact, `.js` `.mjs` `.cjs` javascript, `.jsx` javascriptreact, `.py` `.pyi` python, `.zig` `.zon` zig, `.c` `.h` c, `.cc` `.cpp` `.cxx` `.hpp` `.hh` `.hxx` cpp; a user-added server's: the extension without its dot), with version 1 and the text the tool wrote. Later it sends `textDocument/didChange` with the next version and one whole-text change. Each is followed by `textDocument/didSave` without text. A deleted file, and a moved file's old path, get `textDocument/didClose` when open. Each server keeps at most 256 open files; before a 257th it closes the one given least recently. URIs are `file://` and the absolute path (as `file_tools.resolve` gives it) with every byte outside `A-Z a-z 0-9 - . _ ~ /` written as `%XX` (upper-case hex); incoming URIs must be `file://` with an empty or `localhost` authority, and are percent-decoded and compared to that path byte for byte.
- R16. At most 4 servers are alive per runtime. A fifth (server, root) shuts down the alive server that was given a file least recently and is not in a wait (R22), on a task of its own, as R20 does; when all 4 are in a wait, the new file gets no diagnostics.
- R17. A server that cannot be spawned, does not answer `initialize` within 30 s, answers it with an error, exits or closes its output, or sends unreadable output is broken: its process group is killed, one warning says so, and no (server, root) of that name starts again in this runtime. The warnings: `language server <name> could not start: <reason>; edits go on without its diagnostics until cx restarts`; `language server <name> stopped: <reason>; …` (exit code or signal); `language server <name> sent output cx cannot read: <what>; …`. The edit that met the failure, and every later one, succeeds without diagnostics from it.
- R18. A server that does not read its input cannot hold an edit past its deadline: a write still blocked when the deadline (R21) passes marks the server broken (R17) and kills its group.
- R19. Lines meant for the user (R10, R17) go to a list on the manager, capped at 64 lines, that each front end empties where it empties MCP's lines: the UI (drained at the same points as MCP's lines, `ui/run.zig` `takeMcpEvents` at line ~666, and shown the same gray), `cx ask` (stderr `cx: warning: <line>`) and `cx acp` (stderr).
- R20. When cx ends (UI exit, `cx ask` end, a `cx acp` project closing), every alive server is shut down at once and concurrently: a `shutdown` request, up to 500 ms for its reply, an `exit` notification, stdin closed, up to 500 ms for the process to exit, then its group is killed. This runs alongside MCP's shutdown, so ending cx still takes at most 1.5 s more (MCP's bound, M3a R17). Signal handlers end the groups as for every child.

**Diagnostics**

- R21. After a successful `edit` or `write`, and after an `apply_patch` whose every step was written, the tool gives the manager its written files (each added or updated file, and a move's destination, in patch order, with the text written) and its gone paths (deleted files, moved sources). The tool's text is then appended to as R22–R24 say. A failed tool, a stopped patch, a file no listed server takes, `lsp: false`, an untrusted project, and a broken server give the unchanged text. The deadline is 3,000 ms after the manager is called, and covers starting the server and its handshake: a server not ready by then is not given the file, keeps starting, and is given the next file it takes.
- R22. A push is fresh for a written file when it is a `textDocument/publishDiagnostics` for that file's URI, read after cx wrote the file's `didOpen` or `didChange`, whose `version` is absent or at least the version sent. The wait ends when every written file given to a server has a fresh push and then 150 ms pass with no push from those servers, or at the deadline, whichever comes first. Only a written file with a fresh push gets a block; when none has one, nothing is appended.
- R23. A file's errors are the diagnostics of its last push with `severity` 1 (no severity: not an error), sorted by line then character, stably. Each becomes `ERROR [<line+1>:<character+1>] <message>`, with `character` as the server sent it (UTF-16 units), the message passed through `sanitize.line`, trimmed, cut at a character boundary so that it is at most 500 bytes including the 3-byte `…` that ends a cut message, and with the `<` of every `<diagnostics` and `</diagnostics` (any case, ASCII case-insensitive) written as `&lt;`. A block is `<diagnostics file="<path>">\n<at most 20 lines, joined by \n>[\n... and N more]\n</diagnostics>`, where `<path>` is the file's path relative to `Context.root` (absolute when outside it), escaped by `report.zig` itself: `"` as `&quot;`, `&` as `&amp;`, `<` as `&lt;`, `>` as `&gt;`, and each byte below 0x20 or 0x7F as `?`; other bytes as they are. Caps: per server, the errors of at most 1,000 files are kept (a push for a further file is dropped), each with its first 20 errors after sorting and its count.
- R24. After `edit` and `write`: when the written file has errors, `\n\nLSP errors detected in this file, please fix:\n<block>`. After `apply_patch`: for each written file with errors, in patch order, `\n\nLSP errors detected in <path>, please fix:\n<block>` (`<path>` as in R23, control bytes as `?`). Then, in all three, when other files have errors: `\n\nLSP errors detected in other files:\n` and their blocks joined by `\n`. Other files are the files inside `Context.root`, not written by this call, that have errors in the stores of the servers given a file by this call, most recently pushed first. At most 6 blocks per result: written files first, then others, others at most 5. The whole text then goes through the registry's output cap as any tool output.
- R25. Turn cancel ends the wait at once: the wait wakes on `Context.cancel` and on Io cancellation. The tool returns its text without diagnostics and with status `ok`, since its file was written, and sets `ctx.task_canceled` when Io cancellation was what ended the wait.
- R26. Diagnostics work in every front end and for subagents: the turn's tool context reaches the manager through `tools.Diagnoser`, set by `TurnRig.init` (`cx ask`, `cx acp`), `ui/run.zig` `turnFor`, and copied to children by `subagent/runner.zig`. A worktree child's servers are rooted in its worktree (R12).

**Limits, tests and docs**

- R27. The comptime assert in `runtime.zig` adds `lsp.max_servers` (4) groups per runtime, and still holds with `max_groups = 512`.
- R28. A fake language server (`tests/fake_lsp/fake_lsp.zig`, std only, built for tests and never installed) speaks R14's framing, follows a JSON script (path in argv[1], else `CX_FAKE_LSP_SCRIPT`), and logs every message it receives. The script can: publish diagnostics when the opened or changed text contains a given string, with or without `version`; publish for other files; delay its pushes or its `initialize` reply; never reply; exit after N messages; write a frame with a bad header, an oversized length or a non-JSON body; and send server requests.
- R29. Fuzz targets `lsp_frames` (the frame reader and the handling of one message: publishDiagnostics intake, URI decoding, block formatting) and `lsp_config` (the `lsp` key of one layer, user and project) are registered in `tests/fuzz/targets.json` with seed corpora, and assert that nothing leaks, a block never holds a control byte nor an inner `<diagnostics`/`</diagnostics`, and a block has at most 21 lines between its tags.
- R30. `docs/lsp.md` describes the servers, detection (markers in the project root only, so a repository with markers only in member folders, such as `services/api/go.mod`, gets no diagnostics), trust, the config key, the result format, the limits and failures. `docs/hooks.md` and `docs/mcp.md` name language servers where they describe the trust question and `cx ask`'s warning. `cx --help`'s `--trust-project` line reads "Run this project's hooks, MCP servers and language servers this time; stores no answer". The architecture spec's R37 cites this spec, §2's `lsp/` row reads "LSP clients per (server, root), full-text sync, diagnostics wait" with entry `Manager.afterWrite` and deps `shared, config`, §9 names `lsp_frames` and `lsp_config`, and §11's M4 row names M4a with this spec.

## Design

### Units

- **`src/lsp/lsp.zig`** (front door): re-exports `Manager`, `Server`, `builtins`, `detect`, `Written`, `max_servers = 4`, and the caps. `lsp.Written{root: []const u8, files: []const File{abs: []const u8, text: []const u8}, gone: []const []const u8, cancel: *const std.atomic.Value(bool)}` is `lsp`'s own type, distinct from `tools.Written` (neither module imports the other); `runtime`'s diagnoser adapter converts a `tools.Written` field by field into an `lsp.Written` before it calls `Manager.afterWrite`.
- **`src/lsp/servers.zig`:** the built-in table of R4 (name, command, extensions, markers, languageId per extension); `resolve(builtins, rules) []Server` merges `config.lsp_rules` over the table (R2, R3); `detect(arena, io, env, servers, root, real_root, excluded) []Listed` (R6), which gives each listed server its resolved argv and its line. Pure apart from `stat`/`access` calls.
- **`src/lsp/frame.zig`:** `Reader` over a `std.Io.Reader`: `next(a) ![]u8` returns one body under the caps of R14, or `error.Unreadable` with the reason; `write(w, body)`. `uri.zig`-style helpers `fileUri(a, path)` and `pathOfUri(a, uri) ?[]u8` (R15). The `lsp_frames` fuzz target drives `Reader` and `Client.handle`.
- **`src/lsp/client.zig`:** one server process for one (server, root), on `shared.process.Command.spawn` (as `mcp/stdio.zig` does, but framed by `frame.zig`). Tasks: a reader (frames → `handle`), an exit waiter, and a start watchdog (30 s, cancelled when ready). State `starting → ready → broken | stopped` under a mutex, with an `std.Io.Event`-style signal that every push sets. `handle(msg)`: the `initialize` reply (send `initialized`, mark ready), server requests (R13), `publishDiagnostics` (into the store: sorted errors, first 20 and the count, push sequence number, R23 caps), all else ignored. `open(path, text)` / `close(path)` do R15's bookkeeping (URI → version, least-recently-given order, 256 cap). `send` writes under a write mutex; a send blocked past the caller's deadline marks the client broken and kills its group (R18). `shutdown()` does R20.
- **`src/lsp/manager.zig`:** `Manager{gpa, io, env, listed, trusted, clients (≤ 4), broken names, events (≤ 64), warned_untrusted}` under one mutex, held only for bookkeeping, never across a wait or a write.
  - `init(gpa, io, env, listed, trusted)` (the trust state at load: the stored answer), `deinit()`.
  - `setTrusted(yes)`: R9, R11 (on `false`, shuts every client down on a task of its own).
  - `afterWrite(arena, w: Written) ![]const u8`: R21–R25. For each written file: pick the server (R4), check `lsp`, trust (R10), broken; find or start the client for (server, root) (R12, R16); wait for ready until the deadline; `open`; record the sent version. Then wait (R22), wake on any push, `w.cancel` or Io cancel, at most every 50 ms; then format (R23, R24) with `report.zig`.
  - `takeEvents(a)`: R19. `shutdown()`: R20.
- **`src/lsp/report.zig`:** pure, with its own escaping (R23's rules; it imports nothing from `agent`): `block(w, path, errors, count)` and `text(arena, written, others) []const u8` for R23 and R24. Unit-tested on its own.
- **`src/config/lsp_rules.zig`:** `takeUser` and `takeProject`, modeled on `mcp_rules.zig`: each takes `lsp` out of a layer, so `Config`'s schema-only field `lsp` is always empty after loading. `Loaded.lsp: lsp_rules.Rules{off: bool, entries: []Entry}` where an entry carries `name`, optional `command`, optional `extensions`, optional `disabled`, and whether it came from the project (only `disabled = true` then).
- **`src/config/types.zig`:** `Config.lsp: LspSetting` for the schema only, and `LspEntry{disabled, command, extensions}` with `schema_more` limits. **`src/config/schema.zig`:** a type that declares `schema_bool_or_map = V` is written as `"anyOf":[{"type":"boolean"},{"type":"object","additionalProperties":{<V>},"maxProperties":32,"propertyNames":{"pattern":"^[a-z0-9][a-z0-9-]{0,31}$"}}]`.
- **`src/shared/jsonrpc.zig`:** `parseWithin(a, bytes, max_bytes)`; `parse` calls it with `max_message_bytes` (4 MiB), so MCP and ACP keep their cap.
- **`src/shared/paths.zig`:** `resolveCommand` moves here from `mcp/stdio.zig` (MCP calls it through `shared`), so `lsp` can use it.
- **`src/tools/tool.zig`:** `Diagnoser{ctx, afterWriteFn(ctx, arena, Written) anyerror![]const u8}` and `Written{root, files: []const {abs, text}, gone: []const []const u8, cancel}`; `Context.diagnoser: ?Diagnoser = null`. **`src/tools/diagnose.zig`:** `append(ctx, text, files, gone) !Output` calls the diagnoser and handles R25; `file_tools.runEdit`, `runWrite` and `patch.runApplyPatch` call it after their writes.
- **`src/agent/loop.zig`:** `Turn.diagnoser: ?tools.Diagnoser = null`, copied into each tool `Context`. **`src/runtime/runtime.zig`:** `Runtime.lsp: lsp.Manager`; in `initWith`, after the permissions state (for `real_root`): `lsp.detect`, then `Hooks.init(…, lines)`; `diagnoser()` adapts `lsp.Manager.afterWrite` to `tools.Diagnoser`, converting `tools.Written` to `lsp.Written`; `shutdownServers()` runs `lsp.shutdown` on a task while `mcp.shutdown` runs, and replaces the four `rt.mcp.shutdown()` calls; `skippedLine` gains the third count; the comptime assert (R27).
- **`build.zig`:** builds `tests/fake_lsp/fake_lsp.zig` as an executable next to `fake_mcp`, and adds `fake_lsp_path` (its emitted path) to `mcp_test_opts`, next to `fake_mcp_path`, and `""` to `mcp_exe_opts`; `mcp_test_options` already reaches the unit-test module, the fuzz module and the e2e module, so all three see it, and the release build never compiles the fake.
- **`src/hooks/`:** `fingerprint(list, servers, lsp_lines)` (R7); `Hooks.lsp_lines`, `hasProject()`, `projectLanguageServers()`.
- **Front ends:** `ui/run.zig` (`askTrust` with the lines, `trust(yes)` calls `rt.lsp.setTrusted`, its note adds "and its language servers start on edits"/"and its language servers stop" when there are lines, events drained with MCP's, `turnFor` sets the diagnoser); `ui/extension_commands.zig` (title, intro, `trustText`, `hooksText`, `HookView.lsp_lines`); `cli/ask_cmd.zig` and `acp/sessions.zig` (`rt.lsp.setTrusted` next to `setProjectRuns`, events drained with MCP's); `cli/help.zig` (R30).

### Data flow

1. `Runtime.initWith`: config → `lsp.resolve` → `lsp.detect` (markers, `PATH`) → lines → `Hooks.init` → fingerprint → stored answer → `Manager.init(gpa, io, env, listed, trusted)` with `trusted = hook_lists.runs_project` (the stored "yes"), so in the UI a stored "yes" lets servers start without another call. `cx ask` and `cx acp` then call `rt.lsp.setTrusted(rt.hooks.projectRuns(io))` right after their `setProjectRuns`; the UI calls `setTrusted` only from `trust(yes)`.
2. The model calls `edit`. The tool plans, writes, records the read, and calls `diagnose.append` with the file and its text.
3. `Manager.afterWrite`: deadline = now + 3 s; server for `.zig` is `zls`; trusted; root = nearest `build.zig` folder (zls's workspace marker); no client yet → spawn, `initialize`; the reader task gets the reply, sends `initialized`, marks ready; the edit's task, waiting on the signal, sends `didOpen` v1 and `didSave`; it waits for a fresh push for that URI, then 150 ms of quiet; it formats the block and the other files.
4. The tool returns `edited bad.zig (exact, 1 replacement(s))\n\nLSP errors detected in this file, please fix:\n<diagnostics file="bad.zig">\nERROR [1:16] expected type 'u32', found '*const [2:0]u8'\n</diagnostics>`; the registry caps it; the model sees it in the next request.
5. On exit, `shutdownServers` ends the servers alongside MCP's.

### Decisions beyond the approved design

- The 3 s deadline starts when the manager is called and covers spawn and handshake; a slow start keeps going in the background and serves the next edit (R21). A first edit in a cold Rust project will usually get no diagnostics.
- "Fresh" means a push for the URI read after cx's `didOpen`/`didChange` was written, with `version` absent or at least the version sent; then 150 ms of quiet (otto's debounce) (R22).
- Nothing at all is appended unless a written file got a fresh push, also not other files' errors (R22), reading "no diagnostics within 3 s → result unchanged" strictly.
- `didSave` follows every open or change, because rust-analyzer's `cargo check` errors come on save and cx has saved the file (R15).
- Other files: inside `Context.root`, from the servers this call used, most recently pushed first; 6 blocks per result in all, which also caps an `apply_patch` that writes many files with errors (R24).
- Otto's headings ("LSP errors detected in this file, please fix:" …) are kept, and all three tools add other files (otto's `edit` does not) (R24).
- Errors are sorted by position; messages are sanitized, cut at 500 bytes, and `<diagnostics`/`</diagnostics` inside them defused; the path attribute is escaped (R23).
- A cancelled wait returns the edit's own text with status `ok`, not `[cancelled]`, because the file was written (R25).
- A server's root is workspace-aware: the nearest workspace marker (`Cargo.lock`, `go.work`, a JavaScript lockfile, `build.zig`, `compile_commands.json`; none for pyright) walking up from the file, else the nearest plain marker, else the project root, so a monorepo gets one server rather than one per member (R4, R12). This replaces the approved design's "nearest marker" rule at the coordinator's request.
- User-added servers have no markers: they are listed in every project once their command resolves, and their root is the project root (R4, R6, R12).
- A listed line names the command's path as found on `PATH` plus its arguments; the fingerprint gets the lines only when there is at least one, so projects with no language server keep their stored answers (R6, R7).
- A server gets cx's whole environment, `PATH` included; only the lookup of its program skips the project's folders (R12). The project is trusted by then.
- A broken server is broken by name for the whole runtime, not per root (R17).
- The fifth server evicts the least recently used idle one (R16).
- Language-server warnings travel on a capped event list drained where MCP's are, and shown as MCP's are (gray in the UI), rather than through `Surface` (R19).
- Initialize timeout 30 s; shutdown 500 ms for the reply plus 500 ms for the exit, concurrent with MCP's (R13, R20).
- Server stderr is discarded (no status view to show it) (R12).
- `lsp: true` is accepted as "the defaults" (R1), as in otto.

### Errors

- Every server failure is R17's: it never fails a tool call, a turn or cx's start. Out of memory in `afterWrite` drops the diagnostics and returns the tool's text; `error.Canceled` follows R25.
- Config errors are R2's (user, fatal with file and position, as `mcp_rules` reports them) and R3's (project, warnings).

### Tests

- **Unit** (`src/lsp/*_test.zig`, `config/lsp_rules.zig`, `tools/diagnose.zig`, `hooks/fingerprint.zig`):
  - framing: split headers, both line ends, extra headers, case, the 4 KiB and 16 MiB caps, a missing or bad length, a short body at EOF;
  - URIs: encoding, decoding, `localhost`, non-`file` schemes, bad escapes;
  - config: R1–R3 cases and warnings; schema text;
  - detection: a marker in the root lists the server, one only in a member folder or in the cwd below the root does not; a `PATH` entry in the project ignored, user-added servers, `false`, `disabled`;
  - fingerprint: unchanged without lines; changes with a line added, removed or with another path;
  - against the fake server: handshake and the server requests; `didOpen` then `didChange` versions; `didClose` for delete and move; the 256 open-file cap; a stale versioned push is not fresh; the 3 s deadline with a delayed push (the tool returns within 3.5 s, text unchanged); a slow `initialize` reply served on the next edit; cancel during the wait (returns within 1 s, status `ok`, no block); the format (R23, R24) including `... and N more` and the 6-block cap; the 5-other-files rule and its order; the 1,000-file store cap; crash, unreadable frame, oversized frame and `initialize` error each give one warning and no restart; the 4-server cap and eviction; shutdown within 1.5 s;
  - trust: untrusted gives one warning and spawns nothing; "Don't trust" stops running servers.
- **E2e** (`tests/e2e/lsp.zig`): the fake copied as `zls` into a folder outside the project, first on `PATH`, `build.zig` in the project, `CX_FAKE_LSP_SCRIPT` set:
  - `cx ask --trust-project --yes` with a fake-provider script that writes `bad.zig` with a type error: exit 0, and the tool result in the fake provider's log contains `<diagnostics file="bad.zig">` and the scripted `ERROR [` line (architecture R37);
  - the same without `--trust-project` and with no stored answer: stderr has the skipped line and R10's warning once, the result has no `<diagnostics`, and the fake's log does not exist;
  - a `zls` placed inside the project's own `bin/`, first on `PATH`, is not used.
- **Fuzz:** `lsp_frames`, `lsp_config` (R29).

## Acceptance Criteria

- R1 → unit tests in `config/lsp_rules.zig`: `false`, `true`, an object with each key, each limit just inside and just outside, an unknown key, a 33rd server.
- R2 → unit tests: a user override of `command` and `extensions` replaces them whole; a new server without `command` is a config error naming file and server; `false` then a later user `true`.
- R3 → unit tests: project `disabled: true` and `false` count; project `command`, `extensions`, `disabled: false`, an unknown name and `true` each give the stated warning and change nothing.
- R4 → unit test: `.ts` goes to `typescript-language-server`, `.zon` to `zls`, `.RS` to none; a user server claiming `.go` gets it only when `gopls` is disabled.
- R5 → `zig build schema -- --check schema/config.json` passes in `task ci`; a schema unit test finds the `anyOf` and the limits.
- R6 → unit tests of `detect` (a marker in the root lists the server; a marker only in `services/api/` or in the cwd below the root lists none, and the fingerprint is the same from either cwd; a `PATH` entry inside the project skipped; an absolute user command; the exact line text); e2e: a `zls` inside the project is not used.
- R7 → `hooks/fingerprint.zig` tests: no lines gives the M3a fingerprint byte for byte; a line added, removed or changed changes it; `hasProject()` is true with lines only.
- R8 → `ui/extension_commands.zig` tests of `trustText` and `hooksText` with lines, including the 10-item cap; a UI test (`ui/extension_test.zig`) opens the question for a project with only a language server.
- R9 → `ask_test.zig`/e2e: the skipped line wording for (0,0,1), (1,0,1) and (1,2,3); e2e with `--trust-project` gets diagnostics; an `acp` unit test: no stored "yes", no server; a subagent test gets diagnostics under its parent's trust.
- R10 → unit test and e2e: one warning on the first matching edit, none on the second, none for a file no server takes.
- R11 → UI test: after "Don't trust" the fake's process group is gone within 1.5 s; after "Trust" the next edit starts it.
- R12 → fake-server test: the fake logs `AI_AGENT=cx`, its cwd and `rootUri` equal the nearest workspace-marker folder (a `Cargo.lock` two levels above a member's `Cargo.toml` wins, and two members share one server), else the nearest plain-marker folder; a file outside `Context.root` starts nothing; a worktree child's server is rooted in the worktree.
- R13 → fake-server test: the `initialize` params match; `initialized` follows the reply; each server request gets the stated answer; a 30 s timeout is tested with the watchdog's limit lowered by a test hook.
- R14 → `frame.zig` tests and the `lsp_frames` fuzz target; fake-server tests for a bad header and an oversized frame.
- R15 → fake-server test log: `didOpen` v1, `didChange` v2 with the whole text, `didSave` after each, `didClose` for delete and move, the 257th file closes the oldest; URI tests.
- R16 → fake-server test: five roots give four live servers, the least recently given one stopped; with four waits in progress the fifth file gets no block.
- R17 → fake-server tests (crash, bad frame, `initialize` error, missing program): one warning each, no second start, the edit's text unchanged.
- R18 → fake-server test: a server that never reads its stdin and a large file: the tool returns within 3.5 s and the server is broken.
- R19 → unit test: the 65th line is dropped; e2e: `cx ask` prints the lines as `cx: warning:`.
- R20 → test: with two fake servers alive, `shutdownServers` returns within 1.5 s (bound with slack), the fake logs `shutdown` then `exit`, and both groups are gone.
- R21 → `tools/diagnose.zig` and fake-server tests: `edit`, `write` and a three-file `apply_patch` get blocks; a failed edit and a stopped patch get none and do not call the manager; `lsp: false` gives the unchanged text.
- R22 → fake-server tests: a push before the change and a push with an older `version` are not fresh; a second push within 150 ms replaces the first; no push in 3 s gives the unchanged text, also when other files have errors.
- R23 → `report.zig` tests: severity filter, sort, `... and 2 more` for 22 errors, a message with a newline, an ESC byte, `</diagnostics>` and 600 bytes, a path with `"` and `<`.
- R24 → `report.zig` and fake-server tests: the exact text for `edit` (otto's headings), `apply_patch` per file, other files most recent first, 5 others at most, 6 blocks at most; output past `tool_output.max_bytes` gets the registry's blob handle.
- R25 → fake-server test: the cancel flag set 200 ms into a wait; the tool returns within 1 s with the edit's text, status `ok`.
- R26 → tests: `TurnRig.init` and `turnFor` set the diagnoser; a child turn gets the parent's.
- R27 → the comptime assert compiles.
- R28 → `tests/fake_lsp/fake_lsp.zig` builds in `zig build test` only (absent from the release build; `scripts/check-size-budget.sh` passes) and is used by the tests above.
- R29 → `zig build fuzz -Dfuzz-target=lsp_frames` and `-Dfuzz-target=lsp_config` pass, and `scripts/check-fuzz-registry.py` exits 0.
- R30 → `docs/lsp.md` exists and `grep -n 'services/api/go.mod' docs/lsp.md` finds the member-folder note; `grep -n 'language servers' docs/hooks.md docs/mcp.md` finds the trust question and the `cx ask` warning; the `cli/help.zig` test checks that the help holds `--trust-project   Run this project's hooks, MCP servers and language servers this time; stores no answer`; in the architecture spec, §2's `lsp/` row, found with `grep -F`, reads exactly: cell 2 `LSP clients per (server, root), full-text sync, diagnostics wait`, cell 3 `` `Manager.afterWrite` ``, cell 4 `shared, config`; `grep -F` also finds `2026-12-19-cx-m4a-lsp-design.md` in R37's line and in §11's M4 row, and finds `lsp_frames` and `lsp_config` in §9.

## Risks

- **Every trusted project with a detected server is asked again.** A project with hooks or MCP servers and a newly detected language server gets a new fingerprint, so its stored answer stops counting; in `cx ask` its hooks and servers are skipped until the user answers again or passes `--trust-project`. Mitigation: the docs and the release note say so; projects without a detected server keep their answers (R7).
- **Machine-dependent fingerprint.** Installing a server (say `gopls` for a Go repository) or moving it asks again. That is intended: trust covers what will run.
- **Language servers run project code.** rust-analyzer runs build scripts and proc macros, gopls runs `go list`, typescript-language-server loads the project's `typescript` and its plugins. Mitigation: servers start only after trust (R9), their programs are never looked up inside the project (R6), and the docs say what trusting means.
- **Cold starts miss the 3 s.** rust-analyzer and pyright can take far longer to give their first diagnostics; the first edits then get none. Mitigation: the server keeps starting in the background (R21); docs say so.
- **Markers only in member folders.** Detection reads the project root only (R6), so a repository with `services/api/go.mod` and nothing at its root lists no server: it gets no trust line and no diagnostics. Mitigation: `docs/lsp.md` says so; a user can add a root marker (`go.work`, a root `package.json`) or a user-added server, which needs no marker.
- **Roots in monorepos.** Workspace markers give one server per workspace (R12). Cases left: a workspace without its lockfile yet (a fresh clone before `cargo build` or `npm install`), a Go multi-module repository without `go.work`, and pyright (no workspace marker) still start one server per member folder, up to 4, evicting others (R16). A nested lockfile (a member with its own `package-lock.json`) makes that member its own root, which is usually what its tools expect. Docs say how to get one server: commit the lockfile or add `go.work`.
- **Stale open documents.** A file changed by `shell` after cx opened it stays as cx last sent it in the server, which can give wrong errors for files that import it. Mitigation: every edit sends the whole text again; the 256 cap closes old files; docs say so.
- **Servers that publish without versions.** A push computed for the old text may arrive after the change and count as fresh. Mitigation: versioned pushes are checked (R22); the 150 ms quiet takes the latest push.
- **Column units.** Columns are UTF-16 units as the server sends them; on lines with non-ASCII text they differ from byte or character columns. The format matches otto's.
- **Concurrent children.** Up to 4 children may edit at once and wait on the same server. Mitigation: the manager's mutex is never held across a wait or a write; each wait has its own deadline.
- **Binary size.** A new module adds code. Mitigation: no tables beyond R4; `scripts/check-size-budget.sh` in `task ci`.
