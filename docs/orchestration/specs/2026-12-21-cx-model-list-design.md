# Terminal Model List Design

## Goal

The terminal UI's `/model` list shows the same models as the editor's (`cx acp`) model picker. It shows only providers you can use, plus the models your config names, so `provider.<id>.models` works in both places. For Copilot, cx also asks GitHub which models your account can use, in the background, and lists those instead of its built-in Copilot rows, because Copilot's model ids and the models a plan or organization allows differ from cx's table.

## Context

Two small Vertex fixes come along (R13, R14): users reach the Gemini API's "no API key for google" error, or a custom provider, when they meant Vertex AI.

- `src/ui/commands.zig` `modelItems(arena)` builds the `/model` picker from every row of `gateway.models.table`, for every provider, whether or not a credential exists. It ignores `provider.<id>.models`. It is called from `src/ui/app.zig` (the `.model` command with no name, about line 537). That code sets `app.list = .{ .picker = p, .of = .models }`. Choosing an item calls `app.setModel(label)`. While loading, `App.command` returns `cx is still loading` for `/model` with or without a name (`if (app.phase == .loading)`, about app.zig:520). `src/ui/commands.zig` tests that (about line 203) and checks `modelItems(a).len == gateway.models.table.len` (about line 162).
- `src/acp/sessions.zig` `Sessions.catalog(a, s)` is ACP's M3c R9 list. It lists the built-in models of providers for which `gateway.secrets.hasCredential(&rt.gw, ref)` is true, checked once per provider through a `StringHashMapUnmanaged(bool)`. It then adds every `rt.cfg.provider.map` entry's `models` as `<provider>/<model>`, each once (`appendNew`). It counts calls in `x.sweeps` and calls the `x.on_sweep` test probe. `Sessions.withCurrent(a, current, cat)` puts the current model first; dispatch.zig (about :213, :399) and sessions.zig (about :495) call it. `src/acp/dispatch.zig` calls `catalog` without the server mutex (about lines 209–237). `Credentials.available` reads the secret store once per provider, so a sweep is up to one `security` run per built-in provider on macOS (anthropic, google-cloud, google, openai, chatgpt, copilot). Tests check `sweeps` (dispatch.zig about 879–950; sessions.zig "M3c R9: the model list…" about 754).
- `gateway.secrets.hasCredential` (`src/gateway/secrets.zig:13`) returns false for a provider that is unknown or has no credential, and passes on `Canceled` and `OutOfMemory`. On macOS it can run `security`, the Keychain tool.
- Test harnesses are sealed off from the real environment. The e2e harness (`tests/e2e/harness.zig`) copies only `PATH` and uses a temp `HOME` and `CX_HOME` with `CX_NO_KEYCHAIN=1`. `TestUi.initExtra` (`src/ui/test_ui.zig`) runs `Load.task` synchronously, then `finishLoading`. `fake` has `.auth = .none` (`src/gateway/providers.zig`), so it always counts as having a credential, and it has no rows in the built-in table.
- `src/ui/load.zig` `Load.run` runs on a background task after the first paint. It builds the `runtime.Runtime`, starts MCP, opens the conversation and finds skills. Its comment notes that collecting provider secrets may run `security`. Its results sit in `Load` fields, which are valid once `done` is set, and `Ui.finishLoading` (`src/ui/run.zig`) hands them to the `App`.
- `src/runtime/runtime.zig` is the runtime front door (946 lines). `Runtime` holds `cfg`, `creds` and `gw`.
- Copilot (`src/gateway/providers.zig`): base URL `https://api.githubcopilot.com`, `.auth = .oauth_token`, bearer header; the copilot dialect adds `x-github-api-version` and other headers in `headers`. The GitHub OAuth token from `cx auth login copilot` is the bearer. All HTTP goes through `shared.net.Client` (`fetchAll(gpa, method, url, headers, body, limit)`, `src/shared/net.zig`).
- `Runtime.shutdownServers` (`src/runtime/runtime.zig`) shuts MCP and LSP down before `deinit`; front ends call it, then check `leaked()`. MCP wakes the UI loop through `rt.mcp.wake` (set in `Load.run`).
- `gateway.models.splitRef(ref)` (`src/gateway/models.zig`) splits `provider/model` at the first `/`; it has 11 non-test call sites. `auth.credentials.describe(buf, err, provider_id)` (`src/auth/credentials.zig`) gives `error.MissingApiKey` the text `no API key for <id>: set <ENV>, run \`cx auth login <id>\`, or set provider.<id>.apiKey in ~/.cx/config.jsonc`. `src/cli/auth_cmd.zig` handles `cx auth login|logout <provider>`. `config.load` collects `warnings` that front ends print.
- `docs/ui.md` says `/model` shows "a list of models". `docs/acp.md` describes the editor list.

## Scope and Non-Goals

- In:
  - one shared model-list function in the runtime, used by ACP and the terminal UI;
  - the terminal `/model` picker built from it;
  - docs.
- Out:
  - changing the built-in model table;
  - refreshing the list during a run (a credential added in another terminal appears after a restart);
  - hiding the current model;
  - `/model provider/model` with a name, which still takes any model;
  - `cx ask`'s model list (`cx ask` has no picker; R14's `vertex` name does apply to it);
  - using the limits Copilot reports as the request's output cap (a Copilot model missing from the table keeps the 8,192-token cap);
  - choosing a protocol from Copilot's reply (the `claude-`/`gpt` rules stay);
  - fetching model lists from other providers;
  - other provider aliases.

## Global Constraints

- Zig `0.17.1` only; no dependencies (`build.zig.zon` `.dependencies = .{}`).
- No source file over 1,500 lines (`scripts/check-file-size.sh`).
- Cross-module imports target only front doors (`scripts/check-boundaries.sh`): `src/ui` and `src/acp` reach the new function through `src/runtime/runtime.zig`.
- No network or blocking disk I/O before first paint; credential checks run only on the load task or ACP's handlers, never on the UI loop.
- Pass allocators explicitly; the list lives in the caller's arena.
- A `std.Io` `error.Canceled` is never swallowed.
- Outbound connections only to configured providers: the model-list request goes only to the Copilot base URL cx already uses, only when Copilot has a credential, and only after the first paint.
- Secrets never reach logs, sessions or error messages: a failure names only the HTTP status or the error name, never the body or the token.
- Every parser of outside bytes has a fuzz target registered in `tests/fuzz/targets.json`; every list and buffer has a hard cap.
- Tests never touch the real Keychain, `~/.cx` or real providers: they use the fake provider, a temp `CX_HOME` and test credentials.
- `task ci` exits 0 before every commit.

## Requirements

- **R1:** A runtime function returns this list, with each `provider/model` at most once:
  - first, the built-in models whose provider has a credential, in table order;
  - then each `provider.<id>.models` entry from the config, as `<id>/<model>`.

  `Canceled` and `OutOfMemory` pass through.
- **R2:** While no Copilot list has been fetched, ACP's model list is unchanged in content and order, and is built from the R1 function. The existing M3c R9 tests pass unchanged, including their sweep counts.
- **R3:** The terminal UI computes the R1 list once per run, on the load task, after the runtime is built. The UI loop never checks a credential.
- **R4:** Once loading is done, `/model` with no name opens a picker that lists the current model first (if one is set), then the R1 list without it.
  - A built-in model's detail is its context window, as today (`"<n> context"`).
  - A model that is not in the built-in table shows `from config`.
  - The current model, if it is in neither, shows no detail.
- **R5:** Before loading is done, `/model` (with or without a name) still says `cx is still loading`, unchanged.
- **R6:** If loading is done and the picker would list nothing, `/model` opens no picker and prints: `no models: sign in with cx auth login <provider>, or list models under provider.<id>.models; /model provider/model takes any model`.
- **R7:** `docs/ui.md` and `docs/providers.md` say what `/model` lists, that it is the same list as the editor's, that a provider signed in to elsewhere appears after a restart, and how the Copilot list (R8–R12) is fetched and what happens when it fails.
- **R8:** cx makes at most one Copilot model-list attempt per runtime, on a background task. The attempt starts after loading is done (terminal UI) or once a project's runtime is started (`cx acp`).
  - Its first step, inside the task, is the Copilot credential check. Without a credential it ends with no request and no note.
  - With one, it sends `GET <copilot base URL>/models` with exactly:
    - the bearer from `rt.creds`;
    - `x-github-api-version: 2026-06-01`;
    - `openai-intent: conversation-edits`;
    - `x-initiator: user`.

    These are the Copilot dialect headers for a non-`claude-` model.

  Starting the attempt does no I/O on the UI loop or under ACP's server mutex. Nothing waits for it: a turn can start before it answers.
- **R9:** A total, capped parser reads the reply. At most 1 MiB is read and at most 512 models are kept. A model is kept when all of these hold:
  - its `id` is 1–128 bytes of `A-Z a-z 0-9 . _ -`;
  - `capabilities.type`, when present, is `chat`;
  - `model_picker_enabled`, when present, is not `false`;
  - `policy.state`, when present, is `enabled`.

  `capabilities.limits.max_context_window_tokens`, when it is a positive integer, is kept as the model's context window. Any other shape gives an empty list, never a crash. It has a fuzz target `copilot_models`.
- **R10:** Once the reply gives a non-empty list, the model list (R1) shows `copilot/<id>` for those models, in Copilot's order, in place of the built-in `copilot/` rows. The fetched rows go where the first built-in `copilot/` row was, or after the last built-in row when there is none. Config `provider.copilot.models` entries still follow; an entry equal to a fetched id stays at the fetched place and shows the fetched detail. In the terminal UI the open-or-next `/model` picker shows it without a restart. A fetched model's detail is `"<n> context"` from Copilot's limit, else from the table, else `from Copilot`.
- **R11:** If the request fails, does not end within its deadline (10 s, measured by the task that started it), or gives an empty list, the built-in `copilot/` rows stay. The terminal UI prints one dim line: `could not get your Copilot model list (<reason>); /model shows cx's built-in Copilot models`, where `<reason>` is `HTTP <status>`, `timed out`, `no models`, `reply too large` (more than 1 MiB) or the error name.
- **R12:** Shutdown is never held up for long by the request, and memory it may still use is never freed. `shutdownServers`:
  1. first clears the stored wake;
  2. cancels the request;
  3. waits for it at most 250 ms, alongside the MCP and LSP shutdown (not before it);
  4. if it has not ended, marks it leaked, so `Runtime.leaked()` is true and front ends end the process instead of calling `deinit`. A name lookup cannot always be interrupted.

  `deinit` cancels a request that is still running and then waits for both of its tasks with no bound, so nothing it may use is freed early. Front ends never reach `deinit` with a leaked request, because they check `leaked()` first; a test releases a stuck fetch before it calls `deinit`. Cancellation is never reported as an R11 failure.

- **R13:** For provider `google`, the `error.MissingApiKey` message ends with ` (for Gemini on Vertex AI, use google-cloud/<model>)`. Other providers' messages are unchanged.
- **R14:** `vertex` is another name for `google-cloud` in model refs and in `cx auth login|logout`.
  - `vertex/<m>` works wherever a model ref is accepted: config `model`, `--model`, `/model`, an agent's `model`, `compaction.model`, and ACP's model option. It behaves exactly as `google-cloud/<m>`.
  - cx stores and shows such a ref as `google-cloud/<m>`, so the session, the footer and the model lists name one provider.
  - `cx auth login vertex` and `cx auth logout vertex` act on `google-cloud`.
  - Config keys stay `provider.google-cloud`. In each config layer that has a `provider.vertex` block (user file, project file, `CX_CONFIG_CONTENT`), cx adds the warning `<path>: provider.vertex is not read: use provider.google-cloud`, in the same form as the other config warnings. So `vertex` can no longer name a custom provider, and the docs say so.
  - This applies to `cx`, `cx ask`, `cx workflow` and `cx acp`, and to a model recorded in a resumed session: an old `vertex/<m>` there becomes `google-cloud/<m>`.

## Design

1. **`src/runtime/model_list.zig` (new).** This holds ACP's catalog code, moved from `src/acp/sessions.zig`:
   - `pub fn catalog(a: std.mem.Allocator, rt: *Runtime) error{ OutOfMemory, Canceled }![]const []const u8` and `pub fn withCurrent(a, current, cat) error{OutOfMemory}![]const []const u8` work as `Sessions.catalog` and `Sessions.withCurrent` do today, with the code moved as it is: it checks each provider's credential once per call, through the same `StringHashMapUnmanaged(bool)`.
   - The sweep counter and probe stay in ACP.

   `runtime.zig` exports the file as `pub const model_list = @import("model_list.zig");`.
2. **ACP.** `Sessions.catalog` keeps its signature and its `sweeps`/`on_sweep` bookkeeping, and returns `runtime.model_list.catalog(a, s.rt())`. `Sessions.withCurrent` stays as a one-line forward to `runtime.model_list.withCurrent`, so its callers and tests do not change. The behavior is identical (R2).
3. **Load.** `Load` gets `models: ?[]const []const u8 = null`. As the last step of `Load.run`, after `l.model` is set (so it does not delay the conversation, skills or agents), it sets `l.models = try runtime.model_list.catalog(a, rt)` in `l.arena` (R3). A `Canceled` ends loading as other errors there do.
4. **Hand-over.** `Ui.finishLoading` copies `load.models` into a new `App` field, `catalog: ?[]const []const u8 = null`. The slice lives in the load arena, which lasts as long as the `Ui`.
5. **Picker.** `commands.modelItems(arena, current: ?[]const u8, catalog: ?[]const []const u8)`:
   - With a null `catalog` (only in tests that build an `App` without loading), it returns the whole table, as today.
   - Otherwise it builds `withCurrent` (or just `catalog` when `current` is null or empty) and makes one `picker.Item` per ref. The detail is `"<n> context"` when `gateway.models.table` has the ref; `from config` when the ref is in `catalog` but not in the table (only config can put it there); and empty otherwise, which is only the current model when it is in neither (R4). A current model that config lists but the table does not therefore shows `from config`.
   - `app.zig`'s `.model` branch passes `app.model` and `app.catalog`. If the items are empty, it calls `app.say` with the R6 text instead of opening the picker.

   Choosing an item still calls `app.setModel`. The existing test at commands.zig about line 162 passes `null, null` and keeps its assertion.
6. **Copilot reply parser: `src/gateway/copilot_models.zig` (new).** It exports `pub const Entry = struct { id: []const u8, context_window: ?u64 }` and `pub fn parse(a, bytes: []const u8) error{OutOfMemory}![]const Entry`. It is total, keeps the R9 caps and rules, and reaches the rest of the code through `gateway.zig`. The fuzz target `copilot_models` is registered in `tests/fuzz/targets.json` with a small seed corpus that includes a well-formed reply.
7. **Fetch: `src/runtime/copilot_list.zig` (new); the `Runtime` owns it.**
   - **State.** The state is `idle | fetching | ready([]const Entry) | failed(reason) | leaked`, under a mutex, with memory in an arena of its own. A `deadline_ms` field (default 10,000) is set by tests, and so is an optional fetch function, used in place of `rt.net.fetchAll`, so a test can inject a fetch that ignores cancel.
   - **`Runtime.startCopilotList(wake: ?mcp.manager.Wake)`.** It does no I/O. It stores `wake` under the mutex, sets `fetching` and spawns an outer task with `io.concurrent`. If spawning fails, the state is `failed` (R11). It runs at most once per runtime.
   - **Outer task.**
     1. Checks the credential: `gateway.secrets.hasCredential(&rt.gw, "copilot/gpt-4.1")`. Without one it goes back to `idle` silently.
     2. Starts an inner task for the request and polls it against `deadline_ms`, as `FetchJobs.fetch` (`src/tools/fetch_jobs.zig`) does.
     3. Stores the result.
     4. Calls the stored wake under the mutex, if one is still set.
   - **Inner task.**
     1. Resolves the Copilot provider with model `gpt-4.1`.
     2. Builds the R8 headers in a `secret.Wiping` arena that is wiped after the request: `providers.fixedHeaders(p, .user, …)` plus `rt.creds.headers(arena, "copilot", .bearer, .oauth_token, now_ms)`.
     3. Calls `fetchAll(.GET, "<base>/models", headers, null, 1 << 20)`. `error.StreamTooLong` becomes `reply too large`.
     4. Parses the reply.
   - **Reading the result.** `Runtime.copilotList()` returns the ready entries or the failure reason, read under the mutex.
   - **Shutdown.** `shutdownServers` follows R12 (bounded wait, then leaked). `deinit` cancels and awaits the outer and inner futures with no bound. `Runtime.leaked()` becomes `mcp.leaked() or lsp.leaked() or copilot leaked`.
8. **List merge.**
   - `model_list.withCopilot(a, cat: []const []const u8, fetched: []const gateway.copilot_models.Entry) error{OutOfMemory}![]const []const u8` follows R10. It puts the fetched rows where the first built-in `copilot/` row was, or after the last built-in row when there is none. It drops the other built-in `copilot/` rows, and keeps config refs that are not fetched ids, each once.
   - `model_list.catalog` applies `withCopilot` when `rt.copilotList()` is ready, so ACP picks the list up at its next sweep.
   - For the detail, a fetched entry wins over config: a ref that is both fetched and in config shows Copilot's context, or `from Copilot`.
9. **UI: `src/ui/copilot_list_ui.zig` (new), so `app.zig` and `run.zig` stay under 1,500 lines.**
   - **Start.** `Ui` calls `rt.startCopilotList(<the MCP wake>)` right after `finishLoading`.
   - **Poll.** `pollCopilotList(ui)` runs on every loop iteration, including right after `finishLoading`. It reads the state under the mutex, so a wake that arrives early is never lost: the next iteration sees the state.
     - The first time the list is ready, it sets `app.catalog = withCopilot(...)` in a UI-lifetime arena. If a model picker is open, it rebuilds the picker's items, keeps the filter text, and keeps the selection by label, else index 0.
     - The first time the list failed, it notes the R11 line once.
   - **Items.** `modelItems` gets the fetched entries, so it can show Copilot's context windows (R10).
   - **Test helper.** `TestUi` gets `waitCopilotList(ms)`, which waits (bounded) for the state to leave `fetching` and then calls `pollCopilotList`.
10. **ACP.** `Sessions.startProject` calls `rt.startCopilotList(null)` after the runtime starts. That call does no I/O, so holding the server mutex is fine. Nothing else changes: `catalog` reads the result.
11. **Vertex fixes.**
    - **Error hint.** `describe` appends the R13 text when `id` is `google`.
    - **`canonicalRef`.** `gateway.models` gains `pub fn canonicalRef(a: std.mem.Allocator, ref: []const u8) error{OutOfMemory}![]const u8`. It returns `google-cloud/<m>` (allocated in `a`) for `vertex/<m>`, and `ref` itself otherwise. The result may alias `ref`, so callers never free it, and `a` must outlive the stored ref. `splitRef` stays as it is.
    - **Choke points.** Every model ref passes through `canonicalRef` once, at these places, before it is stored, compared or checked:
      1. `config.load`, on `value.model` and `value.compaction.model` right after `parseFromValueLeaky` builds the `Config` (in the `Loaded` arena).
      2. `subagent.discover`, before `Found.checkModels`, for agent models from both config `agent.*.model` and markdown front matter (in `f.a`).
      3. The result of `startModel` at its callers (`src/ui/load.zig`, `src/cli/ask_cmd.zig`). This covers every `--model`, `CX_MODEL` and the model recorded in a resumed session (`cx -r`, `cx -c`, `cx ask` resume).
      4. `src/cli/workflow_cmd.zig`, where `--model` and `CX_MODEL` are read.
      5. ACP: `Sessions.defaultModel`, and `session/set_config_option`'s model value before it is compared with the list (in the request arena; `AcpSession.setModel` dupes).
      6. The UI: `/model <ref>` (in the command arena; `App.setModel` dupes) and `App.sessionOpened` for a resumed session's model.

      The task tool and workflow steps take their models from these sources and need nothing more.
    - **Auth.** `auth_cmd` maps `vertex` to `google-cloud` before `checkProvider`, for both `login` and `logout`.
    - **Config warning.** `config.load` adds the R14 warning per layer, through the path the other warnings use.
12. **Docs.** `docs/ui.md`'s `/model` row and `docs/providers.md` gain one paragraph each (R7). `docs/providers.md` names `vertex` as another name for `google-cloud`, and says `vertex` can no longer name a custom provider (R14). `docs/smoke.md`'s Copilot section documents the new smoke check (see Acceptance).

## Acceptance Criteria

- **R1 →** Tests in `src/runtime/model_list.zig` build a real `Runtime` as the M3c R9 test does (temp `CX_HOME`, `CX_NO_KEYCHAIN=1`, `ANTHROPIC_API_KEY` in the env, config `{"model":"fake/m","provider":{"fake":{"models":["m","n"]},"anthropic":{"models":["<a built-in anthropic id>"]}}}`). They check that:
  - `anthropic/` built-ins are present and no `openai/`, `google/` or `copilot/` row is;
  - `fake/m` and `fake/n` follow the built-ins;
  - the config entry equal to a built-in appears once.
- **R2 →** The M3c R9 tests in `src/acp/sessions.zig` and `src/acp/dispatch.zig` pass unchanged, sweep counts included; `task ci` exits 0.
- **R3 →** A `TestUi` test (`src/ui/`): after init (which runs the load task), `ui.app.catalog` is non-null and equals `runtime.model_list.catalog` for the same runtime.
- **R4 →** A unit test of `modelItems` with `current = "fake/m"` and a catalog of a built-in ref, `fake/m` and `fake/x` checks:
  - the order is `fake/m` first, then the built-in, then `fake/x`, with no duplicate;
  - the details are `from config` for `fake/m` and `fake/x`, `"<n> context"` for the built-in.
  - A second case with `current = "zz/q"` gives it an empty detail.
- **R5 →** The existing commands.zig test (`/model` → `cx is still loading` while loading) passes unchanged.
- **R6 →** A unit test: with `app.model` empty and an empty catalog, `/model` says the exact R6 text and `app.list` stays null.
- **R7 →** `grep` finds the new sentences in `docs/ui.md` and `docs/providers.md`.
- **R8 →**
  - A runtime test: with a fake HTTP server standing in for the Copilot base URL (`provider.copilot.baseURL` in `CX_CONFIG_CONTENT`, which user config may set), a credential for copilot, and `startCopilotList`, exactly one `GET /models` arrives with the bearer and `x-github-api-version` headers.
  - With no copilot credential, no request arrives and no note is shown.
  - A reply of 1 MiB + 1 gives the R11 line with `reply too large`.
- **R9 →** Unit tests of `parse` cover:
  - a well-formed reply;
  - each filter rule;
  - the 512 cap;
  - a bad id;
  - non-object JSON, which gives an empty list.

  The fuzz target is registered and replays its seeds (`task ci`).
- **R10 →**
  - A `withCopilot` unit test checks the order, the dropped built-ins and the kept config refs.
  - A TestUi test: after `waitCopilotList`, `/model` lists the fetched ids and no built-in-only `copilot/` row.
  - A second TestUi test: with the picker open while the list arrives, the items are rebuilt and the filter text is kept.
- **R11 →** TestUi tests (with `waitCopilotList`) cover the fake server answering 403, answering an empty `data`, and never answering (`deadline_ms` lowered for the test). Each shows the exact R11 line once, with `HTTP 403`, `no models` and `timed out`, and keep the built-in rows.
- **R12 →** Two runtime tests:
  - With the fake server holding the reply, `shutdownServers` returns within the bound, `leaked()` is false and `deinit` is clean under `std.testing.allocator`.
  - With an injected fetch function that ignores cancel, `shutdownServers` returns within 250 ms plus slack and `leaked()` is true. The test then releases the fetch function and deinits.
- **Live (run by the user) →** `CX_SMOKE_COPILOT=1 task smoke` gains a test:
  1. It runs `cx acp` with the smoke home.
  2. It sends `initialize`.
  3. It repeats `session/new` once a second, for at most 15 s, until the list's `copilot/` rows differ from cx's built-in `copilot/` rows in members or order. It would fail only if GitHub's list matched cx's table exactly, which the docs mention.

  This confirms the reply's field names against GitHub. `docs/smoke.md` documents it.
- **R13 →** A unit test in `src/auth/credentials.zig`: `describe(buf, error.MissingApiKey, "google")` ends with the R13 text, and the `my-llm` message has no such text.
- **R14 →**
  - Unit tests: `canonicalRef` maps `vertex/gemini-2.5-pro` to `google-cloud/gemini-2.5-pro` and leaves `google/x` and `vertexai/x` alone.
  - Config tests:
    - `{"model":"vertex/gemini-2.5-pro","compaction":{"model":"vertex/gemini-2.5-flash"}}` loads with both refs as `google-cloud/…`;
    - `{"provider":{"vertex":{}}}` in `CX_CONFIG_CONTENT` gives exactly `CX_CONFIG_CONTENT: provider.vertex is not read: use provider.google-cloud`.
  - A discover test: a markdown agent with `model: vertex/gemini-2.5-pro` keeps its model as `google-cloud/gemini-2.5-pro`, with no "not one cx knows" note.
  - A `startModel`-caller test (UI load or `cx ask`): `CX_MODEL=vertex/x` gives `google-cloud/x`, and a resumed session that recorded `vertex/x` gives `google-cloud/x`.
  - A UI test: `/model vertex/gemini-2.5-pro` sets `google-cloud/gemini-2.5-pro`.
  - An ACP test: with config `provider.google-cloud.models: ["m"]`, `session/set_config_option` with `vertex/m` is accepted and stored as `google-cloud/m`.
  - `auth_cmd` tests:
    - `cx auth logout vertex` removes a stored `google-cloud` credential;
    - `cx auth login vertex` without the OAuth client env prints the existing `google_client_missing` text.
- **e2e (R3, R4) →** In a terminal session with `CX_CONFIG_CONTENT={"model":"fake/m","provider":{"fake":{"models":["extra"]}}}` (the harness gives no built-in provider a credential), `/model` lists `fake/m` then `fake/extra`, and no `anthropic/` row.

## Risks

- **The sweep slows loading.** It can be up to one `security` run per built-in provider on macOS (six today), on top of the one store read `refreshSecrets` does. Mitigation: it runs after the first paint, on the load task, as the last step, so the session, skills and agents are ready first. A message typed during loading waits for loading as it does today, which now includes the sweep: up to six more `security` runs on macOS.
- **A stale list after signing in elsewhere.** This was accepted by the user (R3, R7, documented). `/model provider/model` remains the way around it.
- **The Copilot `/models` endpoint is undocumented.** Its field names (`data`, `id`, `capabilities.type`, `capabilities.limits.max_context_window_tokens`, `model_picker_enabled`, `policy.state`) are taken from how other open-source clients read it, not from GitHub docs. Mitigation:
  - every field is optional except `id`;
  - a reply cx cannot read gives `no models` and the built-in rows (R11);
  - the user's live smoke run confirms the names.
- **A slow network or a stuck name lookup.** Mitigation:
  - nothing waits for the request (R8);
  - a 10 s deadline polled by the outer task;
  - at shutdown, a 250 ms bound and then the C1 leak path (R12).
- **A large plan.** The Copilot list (Design 6–10) builds only on Design 1–5, so the plan gives it its own tasks after them.
- **Moving code changes ACP.** Mitigation: R2 keeps every existing ACP test unchanged.
