# Terminal Model List Design

## Goal

The terminal UI's `/model` list shows the same models as the editor's (`cx acp`) model picker. It shows only providers you can use, plus the models your config names, so `provider.<id>.models` works in both places.

## Context

- `src/ui/commands.zig` `modelItems(arena)` builds the `/model` picker from every row of `gateway.models.table`, for every provider, whether or not a credential exists. It ignores `provider.<id>.models`. It is called from `src/ui/app.zig` (the `.model` command with no name, about line 537). That code sets `app.list = .{ .picker = p, .of = .models }`. Choosing an item calls `app.setModel(label)`. While loading, `App.command` returns `cx is still loading` for `/model` with or without a name (`if (app.phase == .loading)`, about app.zig:520). `src/ui/commands.zig` tests that (about line 203) and checks `modelItems(a).len == gateway.models.table.len` (about line 162).
- `src/acp/sessions.zig` `Sessions.catalog(a, s)` is ACP's M3c R9 list. It lists the built-in models of providers for which `gateway.secrets.hasCredential(&rt.gw, ref)` is true, checked once per provider through a `StringHashMapUnmanaged(bool)`. It then adds every `rt.cfg.provider.map` entry's `models` as `<provider>/<model>`, each once (`appendNew`). It counts calls in `x.sweeps` and calls the `x.on_sweep` test probe. `Sessions.withCurrent(a, current, cat)` puts the current model first; dispatch.zig (about :213, :399) and sessions.zig (about :495) call it. `src/acp/dispatch.zig` calls `catalog` without the server mutex (about lines 209–237). `Credentials.available` reads the secret store once per provider, so a sweep is up to one `security` run per built-in provider on macOS (anthropic, google-cloud, google, openai, chatgpt, copilot). Tests check `sweeps` (dispatch.zig about 879–950; sessions.zig "M3c R9: the model list…" about 754).
- `gateway.secrets.hasCredential` (`src/gateway/secrets.zig:13`) returns false for a provider that is unknown or has no credential, and passes on `Canceled` and `OutOfMemory`. On macOS it can run `security`, the Keychain tool.
- Test harnesses are sealed off from the real environment. The e2e harness (`tests/e2e/harness.zig`) copies only `PATH` and uses a temp `HOME` and `CX_HOME` with `CX_NO_KEYCHAIN=1`. `TestUi.initExtra` (`src/ui/test_ui.zig`) runs `Load.task` synchronously, then `finishLoading`. `fake` has `.auth = .none` (`src/gateway/providers.zig`), so it always counts as having a credential, and it has no rows in the built-in table.
- `src/ui/load.zig` `Load.run` runs on a background task after the first paint. It builds the `runtime.Runtime`, starts MCP, opens the conversation and finds skills. Its comment notes that collecting provider secrets may run `security`. Its results sit in `Load` fields, which are valid once `done` is set, and `Ui.finishLoading` (`src/ui/run.zig`) hands them to the `App`.
- `src/runtime/runtime.zig` is the runtime front door (946 lines). `Runtime` holds `cfg`, `creds` and `gw`.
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
  - `cx ask`.

## Global Constraints

- Zig `0.17.1` only; no dependencies (`build.zig.zon` `.dependencies = .{}`).
- No source file over 1,500 lines (`scripts/check-file-size.sh`).
- Cross-module imports target only front doors (`scripts/check-boundaries.sh`): `src/ui` and `src/acp` reach the new function through `src/runtime/runtime.zig`.
- No network or blocking disk I/O before first paint; credential checks run only on the load task or ACP's handlers, never on the UI loop.
- Pass allocators explicitly; the list lives in the caller's arena.
- A `std.Io` `error.Canceled` is never swallowed.
- Tests never touch the real Keychain, `~/.cx` or real providers: they use the fake provider, a temp `CX_HOME` and test credentials.
- `task ci` exits 0 before every commit.

## Requirements

- **R1:** A runtime function returns this list, with each `provider/model` at most once:
  - first, the built-in models whose provider has a credential, in table order;
  - then each `provider.<id>.models` entry from the config, as `<id>/<model>`.

  `Canceled` and `OutOfMemory` pass through.
- **R2:** ACP's model list is unchanged in content and order, and is built from the R1 function. The existing M3c R9 tests pass unchanged, including their sweep counts.
- **R3:** The terminal UI computes the R1 list once per run, on the load task, after the runtime is built. The UI loop never checks a credential.
- **R4:** Once loading is done, `/model` with no name opens a picker that lists the current model first (if one is set), then the R1 list without it.
  - A built-in model's detail is its context window, as today (`"<n> context"`).
  - A model that is not in the built-in table shows `from config`.
  - The current model, if it is in neither, shows no detail.
- **R5:** Before loading is done, `/model` (with or without a name) still says `cx is still loading`, unchanged.
- **R6:** If loading is done and the picker would list nothing, `/model` opens no picker and prints: `no models: sign in with cx auth login <provider>, or list models under provider.<id>.models; /model provider/model takes any model`.
- **R7:** `docs/ui.md` and `docs/providers.md` say what `/model` lists, that it is the same list as the editor's, and that a provider signed in to elsewhere appears after a restart.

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
6. **Docs.** `docs/ui.md`'s `/model` row and `docs/providers.md` gain one paragraph each (R7).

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
- **e2e (R3, R4) →** In a terminal session with `CX_CONFIG_CONTENT={"model":"fake/m","provider":{"fake":{"models":["extra"]}}}` (the harness gives no built-in provider a credential), `/model` lists `fake/m` then `fake/extra`, and no `anthropic/` row.

## Risks

- **The sweep slows loading.** It can be up to one `security` run per built-in provider on macOS (six today), on top of the one store read `refreshSecrets` does. Mitigation: it runs after the first paint, on the load task, as the last step, so the session, skills and agents are ready first. A message typed during loading waits for loading as it does today, which now includes the sweep: up to six more `security` runs on macOS.
- **A stale list after signing in elsewhere.** This was accepted by the user (R3, R7, documented). `/model provider/model` remains the way around it.
- **Moving code changes ACP.** Mitigation: R2 keeps every existing ACP test unchanged.
