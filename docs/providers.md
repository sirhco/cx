# Providers

A model is named `<provider>/<model>`, for example `openai/gpt-5.5`.

| Provider | Credential | API |
|---|---|---|
| `anthropic` | `ANTHROPIC_API_KEY`, or `cx auth login anthropic` | Messages |
| `openai` | `OPENAI_API_KEY`, or `cx auth login openai` | Responses for the reasoning models in cx's table, Chat Completions for all others |
| `google` | `GOOGLE_API_KEY`, or `cx auth login google` | Gemini |
| `google-cloud` | `cx auth login google-cloud`, or gcloud credentials | Gemini on Vertex AI |
| `chatgpt` | `cx auth login chatgpt` | Responses, on the Codex backend |
| `copilot` | `cx auth login copilot` | Messages for `claude-*`, Responses for the models cx's table marks for it, Chat Completions for all others |
| any other id | `<ID>_API_KEY`, or `cx auth login <id>` | Chat Completions |

cx's model table is built in (`src/gateway/models.zig`). A model that is not in it still works; where the API takes an output limit, cx then asks for at most 8,192 tokens.

`/model` in the terminal and the editor's model picker (`cx acp`) list the same models: the current one, then the built-in models of each provider you have a credential for, in the table's order, then the models your config lists under `provider.<id>.models`, as `<id>/<model>`. In the terminal, cx makes the list once while it starts, so a provider you sign in to elsewhere appears after a restart. `/model provider/model` takes any model, listed or not.

To `google` and `google-cloud`, cx sends the schemas of its own tools as Gemini `parameters`, which take only part of JSON Schema (no `additionalProperties`, for example), and the schemas of MCP tools as `parametersJsonSchema`, as the servers wrote them.

`vertex` is another name for `google-cloud`. `vertex/gemini-2.5-pro` works wherever a model is named: config `model` and `compaction.model`, `--model`, `CX_MODEL`, `/model`, an agent's `model`, and the editor's model option. cx stores and shows it as `google-cloud/gemini-2.5-pro`, also for a session that recorded `vertex/…`. `cx auth login vertex` and `cx auth logout vertex` act on `google-cloud`. Config keys stay `provider.google-cloud`: a `provider.vertex` block is not read, and cx warns about it, so `vertex` can no longer name a custom provider. The `google` provider is the Gemini API with an API key; its missing-key message points at `google-cloud/<model>` for Gemini on Vertex AI.

## API keys

cx takes the first key it finds:

1. The environment variable: the provider id in capitals, with `-` as `_`, then `_API_KEY`. For `my-llm` that is `MY_LLM_API_KEY`.
2. The key stored by `cx auth login <provider>`, which reads it from stdin.
3. `provider.<id>.apiKey` in `~/.cx/config.jsonc`. cx's file tools do not open this file, whatever path leads to it, so the key does not get to the model through them.

`google-cloud`, `chatgpt` and `copilot` take no API key. `cx auth login google-cloud` needs an OAuth client of your own; [smoke.md](smoke.md#google-cloud-vertex-ai) lists that and the gcloud alternatives.

## Other endpoints

`provider.<id>.baseURL` sends a provider's requests to another server. A provider cx does not know needs one:

```jsonc
// ~/.cx/config.jsonc
{"provider": {"my-llm": {"baseURL": "http://localhost:11434/v1"}}}
```

It must start with `https://` or `http://`. Only `~/.cx/config.jsonc` and `CX_CONFIG_CONTENT` can set it; project config cannot. cx adds the rest of the path: `/chat/completions` or `/responses`, `/v1/messages` for Messages, `/v1beta/models/…` for `google`, and `/codex/responses` for `chatgpt`. `google-cloud` does not use it.

**`openai` with a `baseURL` still talks to the server as it would to OpenAI.** It uses the Responses API for the reasoning models in cx's table, and sends `max_completion_tokens` instead of `max_tokens` for the others. A proxy that knows only Chat Completions with `max_tokens` needs another provider id, such as `my-llm` above: those always use Chat Completions with `max_tokens`.

## ChatGPT

`cx auth login chatgpt` signs in with a ChatGPT plan. The browser returns to `http://localhost:1455/auth/callback` (port 1457 when 1455 is busy). With `--no-browser`, open the printed URL on any machine, then paste the URL of the page that fails to load.

**Read this first.** OpenAI offers no OAuth client for other tools, so cx signs in with the public client id of OpenAI's Codex CLI, while naming itself `cx` in its requests. OpenAI's terms may not allow that. OpenAI could block it or act against the account. If that matters to you, use the `openai` provider with an API key, which is the supported way in.

`cx auth logout chatgpt` deletes the local tokens. It does not revoke them at OpenAI; do that in ChatGPT under Settings → Security.

### Ctrl-C during a token refresh

cx refreshes the access token shortly before it expires, or when OpenAI rejects it. OpenAI then replaces the refresh token, and the old one stops working, so cx does not break off a refresh before the new token is saved.

Ctrl-C ends the turn at once even then, but the process can take longer to exit: usually at most 30 seconds, sometimes longer, because looking up the server's name and the Keychain have limits of their own. A second Ctrl-C exits at once and can lose the sign-in. If that happens, run `cx auth login chatgpt` again, with the same `CX_HOME` if you set one.

## Copilot

`cx auth login copilot` prints a code and a github.com URL to enter it at. `--no-browser` only skips opening the page: there is nothing to paste back. The sign-in uses a GitHub OAuth app with the `read:user` scope. `cx auth logout copilot` deletes the local token; revoke it at GitHub under Settings → Applications.

Which models work depends on your Copilot plan and its policies.

cx asks GitHub which models your account can use. In the terminal it asks once loading is done; in an editor, once the project's runtime has started. It sends one `GET https://api.githubcopilot.com/models` per run (to `provider.copilot.baseURL` when you set one), in the background, with your Copilot sign-in, and only when you are signed in. Nothing waits for it: you can send a message before it answers. When it answers, `/model` and the editor's model list show those models in GitHub's order, in place of cx's built-in `copilot/` rows, with the context window GitHub reports. The models you list under `provider.copilot.models` still follow. cx keeps only chat models that the model picker and your policies enable, at most 512. Some business accounts mark every model hidden from the picker; then cx ignores that mark and keeps the chat models your policies enable. If the request fails, takes more than 10 seconds, or lists no models, the built-in rows stay, and the terminal prints one dim line: `could not get your Copilot model list (<reason>); /model shows cx's built-in Copilot models`. The reason is `HTTP <status>`, `timed out`, `no models`, `reply too large` (over 1 MiB) or an error name. A model that GitHub lists and cx's table does not still gets at most 8,192 output tokens, as any model outside the table.

## When a sign-in fails

| Message | What to do |
|---|---|
| `ports 1455 and 1457 are both in use` | ChatGPT accepts no other ports. Close the program that uses them, often another sign-in, or add `--no-browser`, which needs no port. |
| `the sign-in server did not answer in time` | A request took longer than 30 seconds. Check the network and try again. |
| `timed out waiting for the sign-in` | The browser did not come back within 5 minutes. Try again. |
| `the code expired before the sign-in was approved` | The Copilot code ran out. Run the command again for a new one. |
| `the file system that holds ~/.cx does not support file locks` | cx needs a lock to change credentials safely. Set `CX_HOME` to a directory on a file system that has them. |

## Other OAuth clients

`CX_CHATGPT_CLIENT_ID` and `CX_COPILOT_CLIENT_ID` replace the built-in client ids, as do the build options `-Dchatgpt-client-id` and `-Dcopilot-client-id`; the variable wins over the build option. Keep `CX_CHATGPT_CLIENT_ID` set after signing in, because refreshing the token uses it too. A GitHub app needs the device flow enabled.
