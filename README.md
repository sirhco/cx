# cx

> [!WARNING]
> **cx is in active development and is not ready for use yet.** Features are missing, some providers have not been tested against the real service, and commands, config and session files can change without notice. There are no releases.

cx is a lightweight, zero-dependency agentic coding harness written in Zig 0.17.1. It works in your terminal, interactively or one headless turn at a time, with the model providers you configure, and with sessions, permission prompts, and credentials kept local under `~/.cx/`. It sends no telemetry.

## Quick start

Build (needs Zig 0.17.1 and [go-task](https://taskfile.dev) v3):

```sh
task build
```

This makes a debug build, `zig-out/bin/cx`. `task build:release` makes a small, stripped one in the same place. The commands below expect `cx` on your `PATH`.

Give cx a credential for a provider, in one of these ways:

| Provider | Credential |
|---|---|
| Anthropic | `ANTHROPIC_API_KEY`, or `cx auth login anthropic`, which reads the key from stdin |
| OpenAI | `OPENAI_API_KEY`, or `cx auth login openai` |
| Gemini API | `GOOGLE_API_KEY`, or `cx auth login google` |
| Google Cloud (Vertex AI) | `cx auth login google-cloud`, in the browser, and the project in `GOOGLE_CLOUD_PROJECT`; `GOOGLE_CLOUD_LOCATION` defaults to `global`, and can be a region or `us` or `eu` |
| GitHub Copilot | `cx auth login copilot`, with a device code |
| ChatGPT plan | `cx auth login chatgpt`; read [docs/providers.md](docs/providers.md#chatgpt) first |

On a machine without a browser, add `--no-browser` to the last three. `cx auth logout` with a provider's id removes its stored credential. To list the stored ones, never the secrets:

```sh
cx auth list
```

[docs/providers.md](docs/providers.md) lists every provider, its credentials, and the risk of signing in with a ChatGPT plan.

`cx auth login google-cloud` needs `CX_GOOGLE_CLOUD_CLIENT_ID` and `CX_GOOGLE_CLOUD_CLIENT_SECRET`. Google Cloud also works without it: cx falls back to the Application Default Credentials file from `gcloud auth application-default login`, then to `gcloud auth print-access-token`.

Open the interactive UI in your project ([docs/ui.md](docs/ui.md) has its keys and commands):

```sh
cx --model anthropic/claude-sonnet-5-5
```

Or run one turn without it:

```sh
cx ask --model anthropic/claude-sonnet-5-5 "explain src/main.zig"
```

`--yes` runs what would ask, but not dangerous commands, calls that name a secret file, or what a "deny" rule may cover, and `--json` writes the events to stdout as NDJSON:

```sh
cx ask --yes --model anthropic/claude-sonnet-5-5 "fix the failing test"
cx ask --json --model google-cloud/gemini-3.8-flash "list the modules"
```

`-c` continues the newest session of this project, with its model. `-r` and a session id, which cx prints after each turn, continues that one. `--model` switches either to another model.

```sh
cx ask -c "now add a test for it"
```

Piped stdin is appended to the prompt:

```sh
git diff | cx ask --model anthropic/claude-haiku-5-5 "review this diff"
```

Without `--yes`, `cx ask` denies a tool call that needs permission, because nobody can answer the prompt. Exit codes: `0` done, `2` a tool was denied because nobody could allow it, or a hook blocked the prompt, `1` anything else.

`--mode` chooses what runs without asking: `ask`, `accept-edits`, `auto` or `full-access`. [docs/permissions.md](docs/permissions.md) explains the modes, rules and approvals.

Set a default model in `~/.cx/config.jsonc` (`{"model": "anthropic/claude-sonnet-5-5"}`) to drop `--model`. Project config goes in `cx.jsonc` or `.cx/config.jsonc`. It cannot set credentials, provider endpoints, Google Cloud projects or the permission mode, and its permission rules can only ask or deny.

Long conversations are compacted: before a request that would fill the model's context, cx replaces the older part with a summary that keeps your messages word for word (see [docs/ui.md](docs/ui.md#compaction)). The `compaction` settings: `auto` (default `true`) turns the automatic compaction on or off; `threshold` (0.30 to 0.95, default 0.80) is the share of the context window, after room for the answer, at which it starts; `max_tokens` (at least 20000, default 400000) is the most tokens a conversation may have before it is compacted, whatever the window; `model` (`provider/model`, default empty) names the model that writes summaries, instead of the provider's small one. A project may set them too; a `model` whose provider has no credential is not used, and cx says so.

```json
{"compaction": {"threshold": 0.7, "model": "anthropic/claude-haiku-5-5"}}
```

Hooks run your own commands at points of a session, in Claude Code's format: [docs/hooks.md](docs/hooks.md). A project's hooks run only after you trust them in the UI; `cx ask` runs them when you did, or with `--trust-project`, which stores nothing. Skills (`SKILL.md` in `~/.cx/skills`, `.cx/skills`, `.claude/skills` or `.agents/skills`) are instructions the model loads when a task fits, or that you send with `/<name>`: [docs/skills.md](docs/skills.md).

MCP servers give the model more tools, from programs you configure under `mcp`: [docs/mcp.md](docs/mcp.md). A project's servers start only after you trust the project, as its hooks do; `/mcp` shows them.

After an edit, cx asks the file's language server (rust-analyzer, gopls, typescript-language-server, pyright, zls or clangd, when it is on your `PATH`) for errors, and the model sees them in the tool result. Servers start only in a trusted project: [docs/lsp.md](docs/lsp.md).

Agents choose the tools, rules, prompt and step limit of a turn: `build` (the default), `plan` (reads and plans, changes nothing), and your own from the config's `agent` key or `.cx/agents/<name>.md`. `cx --agent plan`, `cx ask --agent plan` and `/agent` choose one; `cx agent list` lists them. With the `task` tool an agent hands work to subagents (`explore`, `general` or yours), up to 4 at once, each in a session of its own and never with more permissions than its parent, and with `worktree: true` in a git worktree of its own. `cx worktree list`, `create` and `remove` manage those worktrees: [docs/agents.md](docs/agents.md).

`cx acp` runs cx as the agent of an editor that speaks the Agent Client Protocol, such as Zed: replies, tool cards with diffs, permission buttons, mode and model pickers, `/compact` and your skills: [docs/acp.md](docs/acp.md).

`cx workflow plan <plan.md>` carries out a plan's `### Task N: Title` sections one by one on a branch and worktree of its own, with a check command and a commit after each task; `cx workflow sdd <plan.md>` runs them up to 4 at once in worktrees of their own, reviews each and merges them back. `cx workflow tdd <plan.md>` goes test-first: for each task an agent writes a failing test, which a second agent judges and cx commits, and then the code that makes it pass without changing that test. You review and merge the branch: [docs/workflows.md](docs/workflows.md).

## Privacy

cx has no telemetry, analytics, crash reporting, or update checks. It connects only to the model providers you configure (and their sign-in endpoints), to configured MCP servers, and to URLs a `web_fetch` tool call asks for.

cx refuses `https` through a proxy (`HTTPS_PROXY` or `ALL_PROXY`, also in lower case) and says so, because the standard library of this Zig version would send the request without encryption. Unset the variable for cx, or put the host in `NO_PROXY`. Earlier versions of cx did send such requests unencrypted: if you used one with a proxy for `https`, replace your API keys and sign in again.

## Development

| Command | What it does |
|---|---|
| `task test` | unit tests |
| `task test:e2e` | end-to-end tests against the built binary, with a fake provider and local mock servers |
| `task fuzz` | replay fuzz corpora, then a short coverage-guided search |
| `task lint` | format, module boundaries, file size, network egress, fuzz registry |
| `task bench` | release binary size and startup time budgets |
| `task ci` | everything CI runs |
| `task smoke` | opt-in live provider round-trips; see [docs/smoke.md](docs/smoke.md) |
