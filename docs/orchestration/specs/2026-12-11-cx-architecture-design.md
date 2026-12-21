# cx — Agentic Coding Harness: Architecture Design

## Goal

Build `cx`, a complete agentic coding harness: a single static Zig binary that matches otto's feature set (multi-provider, permissions, hooks, skills, MCP, subagents, LSP, workflows) while keeping fx's lightweight properties (zero third-party dependencies, small binary, instant startup). It reuses fx's proven low-level modules and adds Google Cloud (enterprise Gemini, formerly Vertex AI) sign-in.

This is the umbrella architecture spec. Each milestone (M1–M4, see Design §11) gets its own detailed spec → plan → implementation cycle that refines the corresponding section here.

## Context

- **cx repo** (`/Users/chrisolson/development/github/cx`): empty except `LICENSE`, `.gitignore`, and orchestration metadata. Single commit `a93ca60`.
- **fx** (`../fx`, Apache-2.0, Zig 0.17.1, `build.zig.zon` has `.dependencies = .{}`): ~1.35M LOC Zig. It markets itself as "tiny", but what is actually small is the binary (8.75–11.5 MiB) and the 2 ms startup, not the codebase. Modules cx will port (all verified present):
  - `src/gateway/sse.zig`: SIMD SSE line splitter with size caps.
  - `src/gateway/request_deadlines.zig`: per-wait network deadlines.
  - `src/gateway/anthropic_messages_protocol.zig`, `responses_protocol.zig`, `chat_completions_protocol.zig`, `openai_codex.zig`, `gemini_interactions_protocol.zig`, `google_gemini.zig`: protocol codecs.
  - `src/core/recovery/recovery.zig`: pure retry planner (no I/O, clock, or allocation). Entry point `step(state, event, now_ms) Plan`; backoff schedule `{1_000, 2_000, 4_000, 8_000, 16_000, 30_000}` ms with jitter; no attempt limit, bounded by `retry_budget_ms` (default 5 min).
  - `src/core/auth/oauth.zig`, `google_oauth.zig`, `chatgpt_oauth.zig`: PKCE and OAuth flows.
    - Google consumer flow: token endpoint `https://oauth2.googleapis.com/token`, scope `.../auth/generative-language.peruserquota`, API `generativelanguage.googleapis.com/v1beta/interactions:createPerUserQuota` (`src/gateway/google_gemini.zig:26`). The token exchange sends both a client ID and a client secret (`google_oauth.zig:57-61`, `build_options.google_oauth_client_secret`).
  - `src/core/hosts/native_keychain.zig`: macOS Keychain.
  - `src/core/shell_command/command_effect.zig`: classifies shell commands as read-only/routine.
  - `src/core/permissions/permissions.zig`: permission modes.
  - `src/core/indexer/`, `src/core/regex/`: in-process gitignore-aware file index and linear-time regex.
  - `src/core/compactor/`: compaction that keeps the full text on disk. (cx's compactor is its own design: `2026-12-14-cx-m2b-compaction-design.md`.)
  - `src/core/agent/presentation/`: markdown block parsing and code highlighting. (`src/ui/render_engine/` is not ported: it depends on most of fx's 208,000-line UI. cx has its own renderer; see `2026-12-12-cx-m1b2-inline-ui-design.md`.)
  - `src/core/shared/net_proxy.zig`, `process_group.zig`: network and process helpers.
  - Fuzz pattern: `src/fuzz_targets.zig` (registry root), `tests/fuzz/targets.json` (entries `{name, module, test, iterations}`), `tests/fuzz/corpus/` (embedded through a generated `fuzz_corpus` build module), and a nightly per-target CI job. `zig build fuzz` replays saved inputs; `zig build fuzz --fuzz=N` searches for new ones.
  - Note: `src/main.zig` (20k lines), `src/core/agent/runtime/orchestrator.zig` (18k), and `src/core/agent/worker_runtime.zig` (15k) are monoliths; cx does not port them.
- **otto** (`../otto`, Apache-2.0, Rust, ~65.6k LOC, 20 crates): a Rust port of opencode. cx ports its *behavior* (not code) for:
  - permission rulesets (`crates/otto-permission`)
  - hooks (`crates/otto-hooks`, 8 events)
  - skills index
  - agents and subagents (`crates/otto-agent`, `crates/otto-session/src/subagent.rs`)
  - MCP client (`crates/otto-mcp`)
  - LSP diagnostics (`crates/otto-lsp`)
  - worktrees (`crates/otto-vcs`)
  - tdd/sdd/plan workflows (`crates/otto-workflow`)
  - layered JSONC config (`crates/otto-config`)
  - Vertex AI provider (`crates/otto-llm/src/providers/vertex.rs`, ADC tokens in `crates/otto-app/src/vertex_auth.rs`)
  - Copilot device flow (`crates/otto-auth/src/providers/copilot.rs`)

  otto has no telemetry, and its "OpenAPI" is only a hand-written route map, which is not needed here.
- **Toolchain:** Zig 0.17.1 at `/opt/homebrew/bin/zig`; go-task at `/opt/homebrew/bin/task`.

## Scope and Non-Goals

- In:
  - Providers: Google Cloud enterprise Gemini (OAuth, gcloud ADC, gcloud CLI token); Google consumer-plan OAuth; Google AI Studio key; Anthropic (API key); OpenAI (Responses and Chat Completions); ChatGPT/Codex OAuth; GitHub Copilot device flow; any OpenAI-compatible endpoint (Ollama, OpenRouter, vLLM, LM Studio).
  - Agent loop with parallel read-only tools, retry, cancel, and resume.
  - Built-in tools; permissions; hooks; skills; compaction.
  - JSONL sessions.
  - Inline scrollback UI; headless `cx ask --json`; ACP over stdio.
  - MCP client; agents and subagents; LSP diagnostics; git worktrees; tdd/sdd/plan workflows.
  - Taskfile developer runner; coverage-guided fuzzing from M1; CI with size, startup, boundary, and network-egress budgets.
- Out:
  - Any telemetry, analytics, crash reporting, or update pings.
  - HTTP server mode and serving an OpenAPI spec.
  - Generating tools from OpenAPI documents.
  - Full-screen TUI.
  - OS-level sandbox (seatbelt/landlock).
  - fx's LLM safety reviewer.
  - Remote sandboxes (Vercel Sandbox).
  - libfx / napi / wasm surfaces.
  - Anthropic subscription OAuth.
  - MCP OAuth; MCP server mode.
  - Claude-on-Vertex.
  - Plugin system.
  - Windows support (deferred; POSIX only for v1).

## Global Constraints

- Language and toolchain: Zig `0.17.1` (`minimum_zig_version = "0.17.1"`). `build.zig.zon` `.dependencies = .{}`: no third-party Zig or C code is linked.
- Platforms: macOS arm64, Linux x86_64, Linux arm64.
- Release binary size: ≤ 5 MiB (macOS arm64, ReleaseSmall, stripped). CI warns at +50 KiB growth per PR.
- Startup: `cx --help` and `cx --version` ≤ 5 ms median, measured with `hyperfine --warmup 10 --runs 50` on GitHub `ubuntu-24.04` x86_64 runners. A run over budget is retried once before failing.
- No source file over 1,500 lines (enforced by `scripts/check-file-size.sh`, with no exemptions). Many fx source files are 2–4k lines. They are trimmed of fx-only features (Vercel, libfx, mods, Slack, permission reviewers) and split into several files when ported, rather than exempted.
- Each `src/<module>/` directory has a front-door file `src/<module>/<module>.zig`. Cross-module imports may only target front-door files (enforced by `scripts/check-boundaries.sh`).
- **No telemetry, analytics, crash reporting, or automatic update checks.** Outbound network connections are made only to:
  - configured model providers and their OAuth/token endpoints;
  - configured MCP servers;
  - `web_fetch`/`web_search` targets requested by a tool call.

  The model table is built into the binary and updated only by releases. Models it does not list are configured in `provider.<id>.models`.

  All HTTP goes through `src/shared/net.zig`; `scripts/check-network-egress.sh` fails CI if any other file uses `std.http` or `std.net`.
- No network or blocking disk I/O before first paint.
- Allocators are passed explicitly. Every queue, buffer, and log has a hard byte or count cap.
- Secrets never reach logs, sessions, or error messages (redaction through `src/shared/secret.zig`).
- Repo-sourced text (AGENTS.md, project config, tool output) is data, never authority. Project config cannot set credentials, a permission mode, or an "allow" rule.
- Code ported from fx keeps its Apache-2.0 header and is listed in `THIRD_PARTY_NOTICES.md` with its source path.
- State directory `~/.cx/` (overridable by `CX_HOME`). Project config: `cx.jsonc` or `.cx/config.jsonc`. Env prefix `CX_`.
- Child processes get the env var `AI_AGENT=cx`.
- Developer entry point is `Taskfile.yml` (go-task v3). CI invokes `task ci` only.
- Every parser of outside bytes ships with a registered fuzz target in the same PR.

## Requirements

**Build, tooling, quality**
- R1. Tasks `build`, `build:release`, `run`, `test`, `test:e2e`, `fmt`, `lint`, `schema`, `fuzz`, `fuzz:long`, `fuzz:repro`, `smoke`, `bench`, `ci`, and `clean` exist (`task --list` shows them).
  - Tasks with no required arguments exit 0 on a clean checkout. `smoke` exits 0 and prints "skipped" when no `CX_SMOKE_*` env var is set.
  - `run` and `fuzz:repro` print usage and exit non-zero when called without arguments.
- R2. `task ci` runs format check, boundary check, file-size check, network-egress check, unit tests, e2e tests, a short fuzz pass, the binary-size budget, and the startup budget, and exits non-zero if any fails.
- R3. Every fuzz target listed in `tests/fuzz/targets.json` is imported by `src/fuzz_targets.zig` and has a seed corpus in `tests/fuzz/corpus/<target>/`. A check fails if any registered target is unimported or missing its corpus.
- R4. A nightly CI workflow fuzzes each registered target for 30 minutes and uploads any crashing input as an artifact. `task fuzz:repro <target> <file>` reproduces a saved input deterministically.
- R5. The release binary meets the size and startup budgets in Global Constraints.

**Providers and auth**
- R6. `cx auth login google-cloud` finishes a loopback PKCE OAuth flow with the `https://www.googleapis.com/auth/cloud-platform` scope and stores the refresh token. The client ID and secret come from build options `-Dgoogle-cloud-client-id` / `-Dgoogle-cloud-client-secret` or env vars `CX_GOOGLE_CLOUD_CLIENT_ID` / `CX_GOOGLE_CLOUD_CLIENT_SECRET`. If no cx credential exists, cx uses the gcloud ADC `authorized_user` file, then `gcloud auth print-access-token`, in that order.
- R7. The `google-cloud` provider streams Gemini responses from `https://{location}-aiplatform.googleapis.com/v1/projects/{project}/locations/{location}/publishers/google/models/{model}:streamGenerateContent?alt=sse`, or from `https://aiplatform.googleapis.com/...` when `location` is `global`. It refreshes the access token when the token is within 300 s of expiry or on a 401, at most once per request.
- R8. `cx auth login google-plan` performs the consumer Google OAuth flow ported from fx `google_oauth.zig`. The client ID and secret come from build options `-Dgoogle-client-id` / `-Dgoogle-client-secret` or env vars `CX_GOOGLE_CLIENT_ID` / `CX_GOOGLE_CLIENT_SECRET`. Google Desktop-app clients require the secret at token exchange.
- R9. Providers `google` (API key), `anthropic` (API key), `openai` (API key; Responses API for models whose entry in the built-in model table `gateway/models.zig` has `reasoning = true`, Chat Completions otherwise), `chatgpt` (OAuth, ported from fx), `copilot` (GitHub device flow), and any custom id with `baseURL` (OpenAI Chat Completions) can each complete a streamed, tool-calling turn.
- R10. Credentials are stored in `~/.cx/auth.json` (mode 0600). On macOS the file is encrypted (XChaCha20-Poly1305) with a 32-byte key held in the login Keychain (service `cx`, account `auth-key`), so the Keychain guards the credentials without hitting its per-item size limits; `CX_NO_KEYCHAIN=1` forces the plain file. `cx auth list` and `cx auth logout <provider>` work.
- R11. All OAuth login flows support `--no-browser`, which prints the URL and accepts a pasted code or redirect URL.

**Agent loop and sessions**
- R12. A turn loops over model steps until the model finishes without tool calls or the step cap is reached (default 200). On the final allowed step, tools are disabled and the model is asked for a summary.
- R13. Within one step, tool calls with `effect = read` run concurrently. All other calls run sequentially in the order the model issued them.
- R14. Transient failures (HTTP 429, 5xx, transport errors, empty streams) are retried by the pure retry planner ported from fx `recovery.step(state, event, now_ms) Plan`.
  - Backoff is 1, 2, 4, 8, 16, then 30 s for every later attempt, with jitter. `Retry-After` is honored when longer.
  - Retries continue until `retry.budget_ms` (default 300000) has elapsed since the first failure. Then the turn fails.
  - A provider context-overflow error yields a `compact_then_retry` plan. Before M2 that plan is treated as a failure.
  - A tool that already finished is never re-executed.
- R15. Cancelling a turn (Esc in the UI, SIGINT in `ask`; the ACP `session/cancel` path arrives in M3 and is verified under R32) stops streaming and running tools within 500 ms and records a synthetic `cancelled` result for each unfinished tool call.
- R16. Sessions are append-only JSONL under `~/.cx/sessions/<project-hash>/<session-id>/`. After `kill -9` mid-turn, `cx -c` resumes the session with valid history: unfinished tool calls get an `interrupted` result.
- R17. Only one process writes a given session at a time. A second writer fails with a clear error.

**Tools**
- R18. Built-in tools `read`, `write`, `edit`, `apply_patch`, `glob`, `grep`, `shell`, `web_fetch`, `web_search`, `todo`, `question`, and `read_tool_result` are available from M1. `skill` arrives in M2 (R26) and `task` in M3 (R36). `web_search` is hidden when no backend is configured. With no interactive sink (in `ask`), `question` returns an error result telling the model to proceed without the user's input.
- R19. `edit` and `write` refuse to modify an existing file that was not read in this session or that has changed on disk since it was last read.
- R20. Tool output larger than `tool_output.max_bytes` (default 32768) is truncated to a preview plus a handle. `read_tool_result(handle, offset, limit)` returns the full stored output.
- R21. `glob` and `grep` run in-process (no subprocess) and respect `.gitignore`.

**Permissions, hooks, skills, compaction (M2)**
- R22. Permission rules, approvals and modes decide whether a call runs, asks or is denied, as `2026-12-13-cx-m2a-permissions-design.md` (R6) says: any "deny" wins; then a "deny" that may match but cannot be checked, danger, the project's "ask", the last match of the user's rules and the approvals, and the mode. From M3 on, an agent's rules can only make this stricter (R36).
- R23. In `auto` mode, edits in the project and commands that cx knows as read-only run without a prompt. Dangerous commands and secret files always ask unless the mode is `full-access`. Both lists are in `2026-12-13-cx-m2a-permissions-design.md` (R10–R13).
- R24. Reading or editing a path outside the project root asks, unless a rule or an approval allows it (`2026-12-13-cx-m2a-permissions-design.md`, R1, R16, R21).
- R25. Hooks for events SessionStart, UserPromptSubmit, PreToolUse, PostToolUse, PreCompact, Stop, SubagentStop, and Notification run as external commands: JSON on stdin, JSON on stdout, default timeout 60 s. The JSON field names and exit-code meanings match Claude Code's hook format:
  - exit 0 with optional JSON output: proceed, unless the JSON gives a `deny` or `ask` decision;
  - exit 2: block, with stderr fed back to the model as the reason;
  - any other non-zero exit, a timeout, or a spawn failure: proceed and log a warning.

  A PreToolUse `deny` blocks the tool, and `ask` routes to the permission gate. SubagentStop fires from M3, once subagents exist. Events, payloads, outputs, trust and limits: `2026-12-15-cx-m2c-hooks-skills-design.md`.
- R26. Skills (`SKILL.md` with `name` and `description` frontmatter) are discovered in `~/.cx/skills`, then the project's `.cx/skills`, `.claude/skills`, and `.agents/skills`. Only the name/description index is in the system prompt. The `skill` tool loads the body, and `/<name>` sends it (`2026-12-15-cx-m2c-hooks-skills-design.md`).
- R27. Compaction (designed in `2026-12-14-cx-m2b-compaction-design.md`) runs before a model step when estimated context use reaches the limit: min(`compaction.threshold` (default 0.80) × (context window − min(max output, 32,000)), `compaction.max_tokens` (default 400,000)).
  - Estimated context use = input + output tokens the provider reported for the last completed step, plus bytes appended since then ÷ 4; without a report since the session was opened or compacted, all history and system prompt bytes ÷ 4.
  - It also runs on `/compact [focus]` and once on a provider context-overflow error (`compact_then_retry`), at most 3 times per turn.
  - The older part of the history becomes one summary message, written by the provider's small model (`compaction.model` overrides): the user's messages word for word, then the summary. The last 2 turns are kept as they are. Summarised tool outputs are stored as blobs with handles. There is no per-turn pruning pass. The session log gets a `compaction` record, and replay rebuilds the same history from it.

**Surfaces**
- R28. `cx` (no subcommand) starts the inline UI. Finished transcript blocks are written to normal terminal scrollback; only the live region is redrawn.
- R29. The inline UI supports markdown rendering, diffs for edits, short tool cards (Ctrl-O prints the full output), `@file` completion, slash commands (`/model`, `/clear`, `/resume`, `/cost` in M1; `/mode`, shift-tab mode cycling, and `/compact` added in M2; `/agents` and `/mcp` added in M3), and a footer showing model, mode, context %, and session cost.
- R30. All external text is stripped of terminal control sequences before rendering.
- R31. `cx ask "<prompt>" [--json] [--model M] [--yes]` runs one turn headlessly, in the mode `--mode` names.
  - `--yes` runs every call that would ask, except dangerous commands, secret files and calls that a "deny" rule may cover (`2026-12-13-cx-m2a-permissions-design.md`, R23).
  - M1a e2e tests that need write, edit, or shell use `--yes`. and appends piped stdin to the prompt. `--json` emits one NDJSON object per agent event. Exit code is 0 on success, 1 on error, and 2 when a required permission was denied because no one could answer the prompt.
- R32. `cx acp` implements the Agent Client Protocol over stdio: initialize, new/load session, prompt with streamed session updates, cancel, and `request_permission` for approvals.

**Extensibility (M3–M4)**
- R33. MCP servers configured under `mcp` (stdio or streamable HTTP with SSE fallback; static headers or bearer auth) expose tools named `mcp__<server>__<tool>`. Server instructions are added to the system prompt. A crashed server is marked unavailable without failing the turn. Details: `2026-12-15-cx-m3a-mcp-design.md`.
- R34. When the total MCP tool count exceeds 40, MCP tools are replaced by a single `toolbox` tool that searches tools and loads their schemas on demand. Details, where `toolbox` runs a tool through `call` and the tool list never changes: `2026-12-15-cx-m3a-mcp-design.md`.
- R35. Built-in agents `build`, `plan` (read-only plus `todo`), `explore` (a read-only subagent, step cap 100), `general` (a subagent), and the hidden `title` and `compaction` agents exist. Custom agents load from the config `agent` key and from `~/.cx/agents/*.md`, `.cx/agents/*.md` and `.claude/agents/*.md` front matter (model, prompt, tools, permissions, steps). Details: `2026-12-16-cx-m3b-agents-design.md`.
- R36. The `task` tool spawns a child session running a named agent. Its rules are the intersection of the parent's and the agent's, so it can never get a permission the parent lacks. Up to 4 children run in parallel. `worktree: true` runs the child in a fresh git worktree. `task_id` resumes a prior child. Details: `2026-12-16-cx-m3b-agents-design.md`.
- R37. After `edit`, `write`, or `apply_patch` on a file whose language server (rust-analyzer, gopls, typescript-language-server, pyright, zls, clangd) is on PATH, cx waits up to 3 s for diagnostics and appends any errors to the tool result. Details, where servers start only in a trusted project and are found by marker files in the project root: `2026-12-19-cx-m4a-lsp-design.md`.
- R38. `cx worktree list|create|remove` manages git worktrees on branches `cx/<name>`. Details: `2026-12-16-cx-m3b-agents-design.md`.
- R39. `cx workflow tdd|sdd|plan <spec.md> [--dry-run] [--auto]` runs otto-equivalent engines. `plan` and `sdd` are M4b-1 (`2026-12-19-cx-m4b1-workflows-design.md`); `tdd` is M4b-2 (`2026-12-19-cx-m4b2-tdd-design.md`).
  - `sdd` parses `### Task N` sections and runs tasks in parallel, each in its own worktree.
  - On a merge conflict, `sdd` stops, keeps the task branch, and reports the conflict. It never discards work.

**Config and privacy**
- R40. Config layers merge deeply in this order: `~/.cx/config.jsonc` → project files from the git root down to the cwd (`cx.jsonc`, then `.cx/config.jsonc`) → `CX_CONFIG_CONTENT`. `instructions` arrays are concatenated and deduplicated. `schema/config.json` (JSON Schema draft-07) is generated by `task schema`, and CI fails if it is stale.
- R41. Project-level config that sets credentials, `permission_mode`, "allow" rules, or hook commands outside the project is ignored with a warning (`2026-12-13-cx-m2a-permissions-design.md`, R22). Hooks defined in project config require a one-time trust prompt per project, asked again when they change (`2026-12-15-cx-m2c-hooks-skills-design.md`, R5–R10).
- R42. cx makes no outbound network connection except to the destinations listed in Global Constraints. It has no telemetry, analytics, crash reporting, or update-check code.

## Design

### 1. Repository layout

```
build.zig, build.zig.zon, Taskfile.yml
THIRD_PARTY_NOTICES.md, AGENTS.md, README.md
schema/config.json
scripts/  check-boundaries.sh check-file-size.sh check-network-egress.sh
          check-fuzz-registry.sh check-size-budget.sh bench-startup.sh fuzz_nightly.sh
src/
  main.zig            wiring only (<300 lines): argv → Runtime → surface
  fuzz_targets.zig    fuzz registry root (imports each file holding a fuzz test)
  cli/ runtime/ config/ auth/ gateway/ agent/ tools/ permissions/ hooks/ skills/
  compactor/ session/ mcp/ subagent/ acp/ lsp/ workflow/ vcs/ ui/ shared/
tests/
  e2e/       binary-level tests against the fake provider (Zig test runner + pty helper)
  fixtures/  recorded SSE streams per protocol
  fuzz/      targets.json, corpus/<target>/
  smoke/     live provider round-trips (opt-in via env)
.github/workflows/ ci.yml, fuzz-nightly.yml
```

### 2. Module responsibilities and interfaces

| Module | Responsibility | Key interface | Depends on |
|---|---|---|---|
| `shared/` | JSON helpers, string maps, `net.zig` (the only HTTP/TCP entry point; proxy support from fx `net_proxy.zig`), `process_group.zig`, `secret.zig`, `sanitize.zig` (strips control sequences) | free functions | std |
| `config/` | Load and merge JSONC layers, validate, trust gate for project config | `Config.load(alloc, cwd) !Config` | shared |
| `auth/` | Credential store (0600 file, encrypted with a Keychain-held key on macOS), PKCE plus loopback server, flows: `google_cloud`, `google_plan`, `chatgpt`, `copilot`; token refresh with single-flight mutex | `AuthStore.token(provider) !Bearer` | shared, config |
| `gateway/` | Provider table, protocol codecs (gemini, anthropic_messages, openai_chat, openai_responses), SSE (fx), deadlines (fx), retry planner (fx `recovery`), model table, `fake` provider | `Gateway.stream(req, sink) !void` emits `Event` | shared, auth |
| `session/` | JSONL log, blobs, meta, index, lockfile, replay/repair | `SessionStore.open/append/replay` | shared |
| `tools/` | `Tool` vtable plus built-ins, output capping and blob handles, read-tracking, the `skill` tool, MCP tools and `toolbox` | `ToolRegistry.run(ctx, call) Result` | shared, session, permissions (via ctx), skills, mcp |
| `permissions/` | Pure decision of rules, approvals and mode; danger rules; read-only commands | `decide(policy, targets) Verdict` (pure) | shared |
| `hooks/` | Spawn hook commands, JSON I/O, timeouts, Claude Code's tool names, the trust file | `hooks.fire(ctx, a, event, payload, list, tool) Outcome`, `hooks.trust.lookup/store` | shared, config |
| `skills/` | Discover and index SKILL.md, `/<name>` expansion | `skills.find(gpa, io, home, root) Set`, `skills.load(a, io, skill)`, `skills.index.section` | shared |
| `compactor/` | Estimate and limit; pure plan of what to summarize and keep; the summary request through gateway; the record and the new history | `plan(arena, history, limit) Plan` (pure), `run.compact(ctx, arena, focus) Outcome` | shared, config, gateway, session |
| `agent/` | Turn/step loop, prompt assembly (system prompt, AGENTS.md chain, skill index, MCP instructions), batch execution | `runTurn(rt, session, msg, sink) !TurnResult` | gateway, tools, permissions, hooks, session, compactor |
| `subagent/` | Agent definitions, `task` tool, permission intersection, child sessions | `Subagents.spawn(parent, spec)` | agent, vcs |
| `mcp/` | MCP client (stdio, streamable HTTP, HTTP+SSE), the server manager | `Manager.start()`, `Manager.ready()`, `Manager.call()` | shared, config |
| `lsp/` | LSP clients per (server, root), full-text sync, diagnostics wait | `Manager.afterWrite` | shared, config |
| `vcs/` | git subprocess wrapper, worktrees | `Worktrees.create/remove/list` | shared |
| `workflow/` | `plan`, `sdd` (M4b-1) and `tdd` (M4b-2) engines: agent turns through `subagent.child.runChild`, checks, commits, reviews, judged failing tests, the test guard and merges | `workflow.run(ctx, engine, plan, opts)` | shared, agent, gateway, permissions, skills, tools, subagent, vcs, runtime |
| `ui/` | Inline renderer (cx's own), composer, markdown/diff, footer; implements `agent.Surface` | `ui.run(options)` | shared, config, runtime, agent, gateway, session, tools |
| `acp/` | JSON-RPC stdio server (ACP v1); one `agent.Surface` per turn, permission questions as `session/request_permission` | `acp.serve(gpa, io, env, in, out, err, Options{model, mode, version})` | agent, config, gateway, permissions, runtime, skills, subagent, tools, shared |
| `cli/` | Subcommand parsing and dispatch; `ask` NDJSON sink | `Cli.run(argv)` | all surfaces |
| `runtime/` | Composition root object holding config, auth, gateway, tools, sessions, MCP, LSP | `Runtime.init/deinit` | everything above |

**Core types**
- `Event = union(enum) { text_delta, reasoning_delta, tool_call_start, tool_call_delta, tool_call_end, usage, finish, retry, error }`. This is the only shape that crosses from gateway to agent, and it is also the `ask --json` wire format.
- `EventSink` is a vtable with these entries:
  - `onEvent(Event)`
  - `onToolResult(ToolResult)`
  - `askPermission(Request) Decision`
  - `askQuestion(Question) Answer`

  The UI, `ask`, and ACP each implement it. With no interactive sink, `askPermission` returns `deny_noninteractive` (exit code 2).

### 3. Turn data flow

```
surface → agent.runTurn
  loop step = 1..cap:
    req = prompt.assemble(session, tools_visible)
    gateway.stream(req) ─Event→ session.append + sink.onEvent
    on tool_call_end: hooks.PreToolUse → permissions.decide → (ask via sink) → admitted
    batch: read-effect calls in parallel (std.Io group), others sequential
    each result: cap → blob → session.append → hooks.PostToolUse → sink.onToolResult
    if finish != tool_calls: hooks.Stop (deny ⇒ synthesize follow-up) → break
  on error: recovery.step(state, event, now_ms) → retry_after(ms) | compact_then_retry | fail
  before each step: compact when the estimate reaches the limit (at most 3 per turn)
```

Cancellation cancels the `std.Io` group. The process groups of running shell commands receive SIGTERM, then SIGKILL after 300 ms.

### 4. Providers and auth

Provider table (`gateway/providers.zig`): `{ id, protocol, base_url, auth_kind, header_style }`.

| id | protocol | auth |
|---|---|---|
| `google-cloud` | gemini (`streamGenerateContent?alt=sse`) | Bearer via `auth/google_cloud.zig` |
| `google-plan` | gemini interactions (ported from fx `gemini_interactions_protocol.zig`) | Bearer via `auth/google_plan.zig` |
| `google` | gemini (generativelanguage v1beta) | `x-goog-api-key` |
| `anthropic` | anthropic_messages (cache_control, thinking) | `x-api-key` |
| `openai` | openai_responses if the model table entry has `reasoning = true`, else openai_chat | Bearer key |
| `chatgpt` | openai_responses (Codex backend, from fx `openai_codex.zig`) | Bearer via `auth/chatgpt.zig` |
| `copilot` | by model: `claude-*` → anthropic_messages, `reasoning = true` → openai_responses, else openai_chat | GitHub token via device flow |
| custom | openai_chat at `provider.<id>.baseURL` | optional key |

**`auth/google_cloud.zig` token sources, in order**
1. The stored cx refresh token, from the loopback PKCE flow with a registered Desktop-app client ID and secret (build options or env vars, per R6).
2. `~/.config/gcloud/application_default_credentials.json` of type `authorized_user`, refreshed against `https://oauth2.googleapis.com/token`.
3. `gcloud auth print-access-token`, run as a subprocess. This covers service accounts and impersonation; Zig std has no RSA signing.

Config: `provider.google-cloud.{project, location}` (default `location: "global"`). Vertex's SSE sometimes omits the blank line between events; the SSE layer tolerates this, and a fixture covers it.

### 5. Tools

- **`Tool` vtable:** `{ name, description, schema_json, effect: read|write|exec|net|meta, run }`.
- **`edit`:** exact old/new string replacement. If that fails, it tries these fallbacks in order: whitespace-normalized match, indentation-insensitive match, line-trimmed match, then unique-anchor (first/last line) match. If no single unique match is found, it returns an error that lists the candidate locations.
- **`read`:** records `(path, mtime, size, hash)` for the staleness check in R19.
- **`shell`:** `{ command, timeout_ms (default 120000, max 600000), background, action: run|stop|status }`. It runs in the user's `$SHELL -c` within a new process group.
- **`web_fetch`:** resolves the host, rejects private and loopback addresses unless config allows them, pins the resolved IP, caps responses at 5 MB, and converts HTML to markdown.
- **`web_search`:** a backend interface. Built-in backends call providers that offer native search (Gemini grounding, OpenAI Responses `web_search`). The tool is hidden otherwise.

### 6. Permissions

- `2026-12-13-cx-m2a-permissions-design.md` has the design. `permissions.decide` is a pure function of rules, approvals, mode and the facts about a call; `tools/targets.zig` collects the facts, and `agent/gate.zig` asks the user.
- **Agents (M3):** the deny ceiling of R36 is one more list of rules that is looked at before everything else.
- **M1 default:** before M2, allow `read`-effect calls and ask for everything else. Interactive surfaces prompt; `cx ask --yes` approves all asks (R31).

### 7. Sessions

```
~/.cx/sessions/index.jsonl                       {id, project, title, created, updated}
~/.cx/sessions/<project-hash>/<id>/log.jsonl     one record per message/event/tool result
~/.cx/sessions/<project-hash>/<id>/blobs/<handle>
~/.cx/sessions/<project-hash>/<id>/meta.json     written via tmp + rename
~/.cx/sessions/<project-hash>/<id>/lock          flock; held by the writer
```

- **Writes:** fsync at each step boundary.
- **Replay:** reads records up to the last complete line, then repairs history by adding `interrupted` results for any open tool calls.

### 8. Surfaces

- **Inline UI:** a small renderer written for cx: finished blocks go to scrollback, and only a live region below them is redrawn. It has a small built-in syntax highlighter (zig, rust, go, ts/js, python, c/c++, json, yaml, shell, markdown). Detailed in `2026-12-12-cx-m1b2-inline-ui-design.md`.
- **`ask --json`:** serializes `Event` and tool results as NDJSON.
- **ACP:** `acp/` maps ACP methods to `Runtime` and `agent.runTurn`, using the same `EventSink`.

### 9. Extensibility

MCP (R33–R34), hooks (R25), skills (R26), agents/subagents (R35–R36), LSP (R37), and workflows (R38–R39) behave as stated in the requirements. Each module's milestone spec fixes its wire formats and file layout.

### 10. Developer tooling: Taskfile and fuzzing

**`Taskfile.yml` tasks**

| task | runs |
|---|---|
| `build` | `zig build` |
| `build:release` | `zig build -Doptimize=ReleaseSmall` |
| `run` | `zig build run -- {{.CLI_ARGS}}` |
| `test` | `zig build test` |
| `test:e2e` | `zig build e2e` |
| `fmt` | `zig fmt src tests build.zig` |
| `lint` | `zig fmt --check`, check-boundaries, check-file-size, check-network-egress, check-fuzz-registry |
| `schema` | regenerate `schema/config.json` |
| `fuzz` | `scripts/fuzz_nightly.sh short` (60 s per target) |
| `fuzz:long` | `scripts/fuzz_nightly.sh long` (30 min per target) |
| `fuzz:repro` | `zig build fuzz-repro -- <target> <file>` |
| `smoke` | `zig build smoke` (needs provider env vars) |
| `bench` | check-size-budget plus bench-startup (hyperfine) |
| `ci` | `lint` → `test` → `test:e2e` → `fuzz` → `build:release` → `bench` |
| `clean` | remove `zig-out`, `.zig-cache` |

**Fuzzing** (fx pattern)
- Fuzz tests use `std.testing.fuzz` and live next to the code they exercise. `src/fuzz_targets.zig` imports each such file, and `build.zig` filters the fuzz binary to the registered tests. `zig build fuzz` replays every saved corpus input (fast and deterministic; part of `task test`). `zig build fuzz --fuzz=<N>` runs a coverage-guided search. `task fuzz` and `fuzz:long` drive the search per target through `scripts/fuzz_nightly.sh`.
- `tests/fuzz/targets.json` holds `{name, module, test, iterations}` entries. Seed corpora in `tests/fuzz/corpus/<target>/` are embedded into the fuzz binary through a generated `fuzz_corpus` build module, as in fx.
- M1 targets:
  - `sse_frames`
  - `gemini_decode`, `anthropic_decode`, `openai_chat_decode`, `openai_responses_decode`
  - `jsonc_config`
  - `oauth_token_response`, `oauth_callback_query`
  - `tool_args`
  - `session_replay`
  - `edit_apply`, `patch_apply`
  - `markdown_render`
  - `sanitize_terminal`
- Later targets: M2 `permission_command`, `permission_patterns`, `permission_rules`, `permission_store`, `git_config`, `git_index`, `hook_output`; M3 `jsonrpc_acp`, `mcp_messages`; M4 `lsp_frames` and `lsp_config` (M4a), `workflow_plan` and `workflow_status` (M4b-1), `workflow_red_diff` (M4b-2); C1 `worktree_gitdir`.
- Each target asserts properties, not just "no crash":
  - decode→encode round-trips where a codec has both directions;
  - session replay always yields valid history;
  - sanitized output contains no ESC/CSI bytes;
  - nothing leaks under `std.testing.allocator`.
- CI: each PR runs `task fuzz` (60 s per target). `fuzz-nightly.yml` runs one job per target, uploads crashing inputs as artifacts, and opens an issue titled `Nightly fuzz failure: <target>`. A fix lands with the crashing input added to the corpus and a regression test that fails first.

### 11. Milestones

| Milestone | Delivers | Requirements |
|---|---|---|
| **M1a Headless core** | build/Taskfile/CI/fuzz skeleton, shared, config, credential store, gateway (gemini, anthropic_messages, openai_chat protocols; fake provider; `google-cloud`, `anthropic`, custom OpenAI-compatible providers), agent loop, core tools, sessions, `cx ask`; M1 permission default (§6) | R1–R5, R6, R7, R10, R11 (google-cloud flow), R12–R21, R31, R40, R42; R9 for `anthropic` and custom |
| **M1b Providers + UI** | openai_responses protocol; `google-plan`, `google`, `openai`, `chatgpt`, `copilot` providers and their auth flows; inline UI | R8, R9 (remaining providers), R11 (remaining flows), R28–R30 |
| **M2 Control** | permissions and mode switching (`/mode`, shift-tab, `--mode`), hooks, skills, compaction, project-config trust gate | R22–R27, R41 |
| **M3 Extend** | M3a: MCP plus toolbox (`2026-12-15-cx-m3a-mcp-design.md`); M3b: agents/subagents/`task`, `vcs/` worktree service and `cx worktree` (needed by `task worktree: true`) (`2026-12-16-cx-m3b-agents-design.md`; phase 1, agents for the primary conversation, done; phase 2, the `task` tool and its children without worktrees, done; phase 3, worktrees and `cx worktree`, done); M3c: ACP, `cx acp` (`2026-12-18-cx-m3c-acp-design.md`), done | R32–R36, R38 |
| **M4 Power** | M4a: LSP diagnostics (`2026-12-19-cx-m4a-lsp-design.md`), done; M4b-1: workflows `plan` and `sdd` (`2026-12-19-cx-m4b1-workflows-design.md`), done; M4b-2: workflow `tdd` (`2026-12-19-cx-m4b2-tdd-design.md`), done | R37, R39 |

M1a and M1b are separate milestone specs and plans. M1a is fully usable headless before any UI work starts.

### 12. Error handling

- **Gateway errors:** `transport`, `http_status{code, body_preview}`, `context_overflow`, `auth_expired`, `stream_malformed`, `deadline`.
- **Deadlines:** connect plus first byte 30 s; idle between stream events 120 s.
- **`auth_expired`:** cx refreshes once. If that fails, it surfaces `run: cx auth login <provider>`.
- **Tool failures:** returned to the model as structured error results, never thrown through the loop.
- **Hooks, MCP, LSP:** failures degrade the feature without failing the turn.
- **Config errors:** reported as `file:line:col key: message`.
- **Logs:** `~/.cx/logs/cx-YYYY-MM-DD.log`, level from `CX_LOG` (`debug|info|warn`, default `warn`), redacted, capped at 10 MiB per file with 5 files kept.

### 13. Testing

- **Unit tests:** inline per file (`task test`). Pure modules (recovery, permissions.decide, compactor.plan) use table-driven tests.
- **Protocol tests:** recorded SSE fixtures in `tests/fixtures/<protocol>/`.
- **Fake provider:** `--provider fake --fake-script <file>` replays scripted events for deterministic loop, permission, resume, and cancel tests.
- **E2E:** `tests/e2e/` drives the built binary (headless and pty).
- **Smoke:** `tests/smoke/` runs live provider round-trips, only when `CX_SMOKE_<PROVIDER>=1`.
- **Fuzz:** as in §10.

## Acceptance Criteria

- R1 → `task --list` shows all 15 tasks. On a clean clone, each argument-free task exits 0. `task smoke` prints "skipped" without env vars. `task run` and `task fuzz:repro` without arguments print usage and exit non-zero.
- R2 → Introduce in turn a fmt violation, a cross-module non-front-door import, a 1,501-line file, a `std.http` use outside `shared/net.zig`, a failing test, and an oversized binary. `task ci` exits non-zero for each.
- R3 → Remove an import from `src/fuzz_targets.zig`; `task lint` fails. Delete a corpus dir; `task lint` fails.
- R4 → `fuzz-nightly.yml` matrix lists every target. A planted crashing input reproduces with `task fuzz:repro <target> <file>` (non-zero exit, same panic).
- R5 → `task bench` reports binary ≤ 5 MiB and `cx --help` median ≤ 5 ms.
- R6 → `cx auth login google-cloud --no-browser` stores a credential. With no cx credential and an ADC file present, a turn succeeds. With neither present but gcloud logged in, a turn succeeds (smoke test).
- R7 → Fixture test asserts the URL for `us-central1` and `global`. A unit test with a fake clock refreshes at expiry minus 300 s and once on a 401. The dropped-blank-line SSE fixture parses.
- R8 → `cx auth login google-plan --no-browser` completes with `CX_GOOGLE_CLIENT_ID` and `CX_GOOGLE_CLIENT_SECRET` set (smoke). Without them it fails with a message naming both env vars.
- R9 → `task smoke` with each provider's env flag completes a turn that calls `read` and returns text. The custom provider passes against Ollama.
- R10 → On macOS the Keychain holds the `cx`/`auth-key` item and `~/.cx/auth.json` starts with `cx1:` (no plaintext secret in the file). On Linux `~/.cx/auth.json` is plain JSON with mode 0600. `cx auth list` and `logout` change what is stored.
- R11 → Each login flow with `--no-browser` prints a URL and accepts a pasted code (e2e with a mocked token endpoint).
- R12 → Fake-provider e2e: a script that always calls tools stops at the cap, and the last request has no tools.
- R13 → Fake-provider e2e: three `read` calls overlap in time (timestamps); a `write` and a `shell` call do not.
- R14 → Recovery planner table tests with a fake clock cover each error class, the 1/2/4/8/16/30 s schedule, `Retry-After`, and budget exhaustion at 300000 ms. An e2e test with a 429 then success shows no re-execution of a finished tool.
- R15 → An e2e test sends SIGINT during a `shell sleep 30`; the process exits within 500 ms and the log contains a `cancelled` result.
- R16 → An e2e test runs `kill -9` mid-tool, then `cx -c`. Replay succeeds, history contains an `interrupted` result, and the next turn succeeds.
- R17 → A second `cx -r <id>` while the first holds the session exits non-zero with a "session in use" message.
- R18 → `cx ask --json "list your tools"` with the fake provider shows the tool list. `web_search` is absent without a backend.
- R19 → An e2e test edits without a prior read and gets an error; read, modify externally, then edit, and gets an error.
- R20 → A tool producing 100 KB returns a ≤ 32 KiB preview plus handle, and `read_tool_result` returns the remaining bytes.
- R21 → A test asserts no child process spawns during `grep`/`glob`, and an ignored file is not returned.
- R22 → The acceptance criteria of R6 in `2026-12-13-cx-m2a-permissions-design.md`; in M3, the agent deny ceiling holds against an approval.
- R23 → In `auto`, `git status` runs unprompted, `rm -rf build` asks, and `cat .env` asks. In `full-access`, none ask.
- R24 → Reading `/etc/hosts` asks. An "allow" rule for it suppresses the question.
- R25 → A Claude Code-format PreToolUse hook script that returns deny blocks a `shell` call. A hook exiting 2 blocks and its stderr reaches the model. A hook exiting 1, or sleeping past its timeout, lets the call proceed with a logged warning.
- R26 → The system prompt contains the skill name/description but not the body. The `skill` tool returns the body.
- R27 → A unit test of the estimator (reported usage + bytes÷4) and the limit passes. A fake-provider session pushed past the limit compacts before its next step; user messages are quoted unchanged; summarised outputs are retrievable via handle; a resumed session has the same history.
- R28 → A pty e2e test shows finished blocks in the scrollback buffer after the live region redraws.
- R29 → A pty e2e test exercises each slash command and shift-tab. The footer shows model/mode/context%/cost.
- R30 → Fuzz target `sanitize_terminal` passes. An e2e test with tool output containing `\x1b]52;` shows it stripped.
- R31 → `echo hi | cx ask --json "x"` emits valid NDJSON, and the fake provider sees "x\nhi". Exit code is 2 when a write needs approval, no interactive sink exists, and `--yes` is absent. The same run with `--yes` performs the write and exits 0. A `question` call in `ask` returns an error result.
- R32 → An ACP conformance e2e test (scripted JSON-RPC client) covers initialize, session/new, prompt, cancel, and permission request.
- R33 → An e2e test with a stub stdio MCP server lists and calls `mcp__stub__echo`. Killing the server mid-session marks it unavailable and the turn continues.
- R34 → With a stub exposing 50 tools, only `toolbox` is visible, and loading one tool makes it callable.
- R35 → `cx agent list` shows built-ins plus a `.cx/agents/foo.md` agent. `plan` cannot call `write` (`tests/e2e/agents.zig`).
- R36 → A child of a `plan` parent cannot write even if its agent allows writes. Four children overlap in time (`tests/e2e/tasks.zig`). `worktree: true` creates `cx/<name>`.
- R37 → An e2e test writes a Zig file with a type error (zls on PATH), and the tool result contains the diagnostic.
- R38 → `cx worktree create x` creates branch `cx/x`, `list` shows it, and `remove` deletes it.
- R39 → `cx workflow sdd fixture.md --dry-run` lists 3 tasks. A conflicting fixture stops with the branch kept. `cx workflow tdd` on a one-task fixture ends with two commits, the first `task 1: failing test: …`.
- R40 → Merge tests over layered fixtures. `task lint` fails when `schema/config.json` is stale.
- R41 → A project config with `permission_mode` or an "allow" rule logs a warning and has no effect. A project hook is not run before the trust prompt.
- R42 → `scripts/check-network-egress.sh` passes. An e2e test running a full fake-provider session under a network-deny harness (Linux: unshare `-n` with loopback only; fake provider on loopback) completes with no other connection attempts. `grep -ri "telemetry\|analytics"` in `src/` finds only the no-telemetry statement.

## Risks

- **Google OAuth client registration:** `google-cloud` and `google-plan` need a registered Google OAuth client. Mitigation: client IDs are build/env options, the gcloud ADC and gcloud CLI fallbacks work without any cx client ID, and `--no-browser` covers headless use.
- **Consumer Gemini plan API stability:** the endpoint fx uses (`generativelanguage.googleapis.com/v1beta/interactions` with the `generative-language.peruserquota` scope) is newer and may change. Mitigation: isolated in one protocol file plus fixtures; smoke test catches drift.
- **5 MiB budget vs. ported fx code:** fx's binary is 8.75–11.5 MiB. Mitigation: port only the listed modules; size check per PR; compress cold text assets (fx `build_cold_blobs.zig` pattern) if needed.
- **Zig 0.17 std API churn:** a future Zig version may break builds. Mitigation: pin 0.17.1 in `build.zig.zon` and CI; upgrade deliberately.
- **Size of M1:** 7 providers plus 5 auth flows. Mitigation: the split into M1a (headless core, 3 providers) and M1b (remaining providers and UI) is mandatory.
- **Ported code inheriting fx coupling:** fx modules may import fx internals. Mitigation: each port is adapted to cx's front-door boundaries and gets its own tests and fuzz target before merge.
- **Neither fx nor otto has an OS-level sandbox:** cx relies on permission rules and worktrees. Mitigation: dangerous commands and secret files ask outside `full-access` mode, and a project cannot set the mode or allow anything.
