# Third-party notices

cx ports code from vercel-labs/fx (Apache License 2.0, https://github.com/vercel-labs/fx).
Each ported file starts with `// Ported from vercel-labs/fx <path> (Apache-2.0).`

| cx file | fx source |
|---|---|
| `scripts/fuzz_nightly.py` | `scripts/fuzz_nightly.py`; `display`, `show_error`, `INVISIBLE_LAYOUT` from `scripts/zig_imports.py` |
| `src/shared/secret.zig` | `src/core/auth/secret.zig` (tests using fx `testing_allocator.zig` dropped; `redact` is cx-only) |
| `src/shared/text.zig` | `repeat` from `src/core/shared/text_utils.zig` |
| `src/shared/deadlines.zig` | `src/gateway/request_deadlines.zig` |
| `src/gateway/sse.zig` | `src/gateway/sse.zig` (adds `line_events`; tests using fx `testing_allocator.ReleaseScan` dropped) |
| `src/auth/jwt.zig` | `src/core/auth/jwt_claims.zig`; the account claim from `src/core/auth/chatgpt_oauth.zig` |
| `src/auth/chatgpt.zig` | endpoints, client id, scopes and refresh rules from `src/core/auth/chatgpt_oauth.zig` (token cache is cx-only) |
| `src/gateway/protocols/openai_responses.zig` | `src/gateway/responses_protocol.zig` (encoder and decoder rewritten for cx events; unsupported parts dropped) |
| `tests/fixtures/openai_responses/text.sse` | `tests/e2e/fixtures/custom-endpoint-captures/responses-text.sse` (unchanged) |
| `tests/fixtures/openai_responses/tool_call.sse` | `tests/e2e/fixtures/custom-endpoint-captures/responses-tool-call.sse` (unchanged) |
| `src/shared/regex.zig` | `src/core/regex/regex.zig` (adds `matchesBounded` with a work budget, charging epsilon-closure visits, and a cancel flag; `matches` swaps its state lists by pointer) |
| `src/shared/wildmatch.zig` | `src/core/indexer/wildmatch.zig` (the `debug_trace` log on budget exhaustion dropped; adds `matchCounted` work metering) |
| `src/tools/search/ignore.zig` | `src/core/indexer/ignore.zig` (adds `decideCounted` work metering, a sorted plain-name lookup and a suffix shortcut) |
| `src/tools/search/search_fuzz.zig` | `regex_compile` target from `src/core/regex/regex_fuzz.zig` (adapted as `regex_compile_match`; adds `gitignore_parse`) |
| `src/ui/width_data.zig` | `src/core/shared/unicode_display_data.zig` (wide and emoji-presentation ranges merged; emoji sequences dropped; `zero` and `pictographic` are cx-only) |
| `src/ui/block_parse.zig` | `src/core/agent/presentation/block_parse.zig` (footnotes, definitions, setext headings and indented code dropped; one list parser; helpers from `text_util.zig` replaced) |
| `src/ui/highlight.zig` | keyword lists from `src/core/agent/presentation/code_highlight_languages.zig` (some words added; the tokenizer is cx-only) |
| `src/permissions/command_lex.zig` | `src/core/shell_command/command_lex.zig` |
| `src/mcp/sse.zig` | `src/mcp/protocol/sse.zig` (adds the `event` field and the 4 MiB event cap; `readLine` and `endpointUrl` are cx-only) |
