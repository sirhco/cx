# cx

cx is a lightweight, zero-dependency agentic coding harness written in Zig 0.17.1. It runs headless turns against configured model providers from the command line, with sessions, permission prompts, and credentials kept local under `~/.cx/`. It sends no telemetry.

## Quick start

Build (needs Zig 0.17.1 and [go-task](https://taskfile.dev) v3):

```sh
task build                  # debug build -> zig-out/bin/cx
task build:release          # ReleaseSmall, stripped
```

Sign in to a provider:

```sh
cx auth login google-cloud                # OAuth in the browser (--no-browser to paste a code)
export GOOGLE_CLOUD_PROJECT=my-project    # Vertex AI project; GOOGLE_CLOUD_LOCATION defaults to global

export ANTHROPIC_API_KEY=...              # or: cx auth login anthropic (reads the key from stdin)
export OPENAI_API_KEY=...                 # or GOOGLE_API_KEY for google/<gemini model>
cx auth login copilot                     # GitHub Copilot, with a device code
cx auth login chatgpt                     # ChatGPT plan; read docs/providers.md first

cx auth list                              # stored credentials, never the secrets
cx auth logout anthropic
```

[docs/providers.md](docs/providers.md) lists every provider, its credentials, and the risk of signing in with a ChatGPT plan.

`cx auth login google-cloud` needs `CX_GOOGLE_CLOUD_CLIENT_ID` and `CX_GOOGLE_CLOUD_CLIENT_SECRET`. Google Cloud also works without it: cx falls back to the Application Default Credentials file from `gcloud auth application-default login`, then to `gcloud auth print-access-token`.

Run a turn:

```sh
cx ask --model anthropic/claude-sonnet-5-5 "explain src/main.zig"
cx ask --json --model google-cloud/gemini-2.5-flash "list the modules"   # NDJSON events on stdout
cx ask --yes --model anthropic/claude-sonnet-5-5 "fix the failing test"  # approve every permission prompt
cx ask -c "now add a test for it"                                        # continue the newest session here, with its model
cx ask -r <session-id> "keep going"                                      # continue a given session; --model switches model
git diff | cx ask --model anthropic/claude-haiku-5-5 "review this diff"    # piped stdin is appended to the prompt
```

Without `--yes`, a tool call that needs permission is denied, because nobody can answer the prompt. Exit codes: `0` done, `2` a tool was denied for want of `--yes`, `1` anything else.

Set a default model in `~/.cx/config.jsonc` (`{"model": "anthropic/claude-sonnet-5-5"}`) to drop `--model`. Project config goes in `cx.jsonc` or `.cx/config.jsonc`. It cannot set credentials, provider endpoints or Google Cloud projects, or `full-access` mode.

## Privacy

cx has no telemetry, analytics, crash reporting, or update checks. It connects only to the model providers you configure (and their sign-in endpoints) and to URLs a `web_fetch` tool call asks for.

## Development

```sh
task test        # unit tests
task test:e2e    # end-to-end tests against the built binary, with a fake provider and local mock servers
task fuzz        # replay fuzz corpora, then a short coverage-guided search
task lint        # format, module boundaries, file size, network egress, fuzz registry
task bench       # release binary size and startup time budgets
task ci          # everything CI runs
task smoke       # opt-in live provider round-trips; see docs/smoke.md
```
