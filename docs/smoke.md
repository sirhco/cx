# Live smoke tests

`task smoke` runs one live round-trip per provider whose flag is set. With no flag set every test is skipped and the task exits 0. The smoke tests are never part of `task ci`, because they need real credentials and the network.

Build first (`task build`); `task smoke` runs `zig-out/bin/cx`.

Each test makes a temp git repo holding a `README.md` with `Zebra stripes are unique.` and runs this, with the model of its provider:

```sh
cx ask --yes --model anthropic/claude-haiku-5-5 "Use the read tool to read README.md, then reply with only its first word."
```

It passes when cx exits 0, the session log has a `read` tool call, and stdout contains `Zebra`. The ChatGPT and Copilot tests do not check the session log.

## Environment

The child process gets `CX_NO_KEYCHAIN=1` and a temp `CX_HOME` (the [ChatGPT and Copilot](#chatgpt-and-copilot-sign-in) tests use a home you name), so credentials stored with `cx auth login` in your real `~/.cx` or Keychain are not used, and the real `~/.cx` is never written. Only these variables are copied from your environment: `PATH`, `HOME`, `ANTHROPIC_API_KEY`, `OPENAI_API_KEY`, `GOOGLE_API_KEY`, `SMOKE_API_KEY`, `GOOGLE_CLOUD_PROJECT`, `GOOGLE_CLOUD_LOCATION`, `CLOUDSDK_CONFIG`, and for ChatGPT and Copilot also `CX_CHATGPT_CLIENT_ID`. `HOME` is copied so gcloud and its ADC file are found.

On failure a test prints only cx's exit code, never its output or environment, which can hold keys. To see the error, rerun the command by hand. For ChatGPT and Copilot use the commands in [their section](#chatgpt-and-copilot-sign-in), never the plain `cx ask`. For the others, an empty home keeps your real `~/.cx` and Keychain out of it, as in the test. Put the model that failed in place of this one:

```sh
dir=$(mktemp -d) && CX_HOME=$dir CX_NO_KEYCHAIN=1 zig-out/bin/cx ask --yes --model anthropic/claude-haiku-5-5 "Use the read tool to read README.md, then reply with only its first word."
```

The custom provider also needs its config in `CX_CONFIG_CONTENT`, shown [below](#custom-openai-compatible-provider).

## Anthropic

Needs `ANTHROPIC_API_KEY` in the environment.

```sh
CX_SMOKE_ANTHROPIC=1 task smoke
```

Model: `anthropic/claude-haiku-5-5`.

## OpenAI and Google (API keys)

OpenAI needs `OPENAI_API_KEY` in the environment, and uses `openai/gpt-5.4-mini`:

```sh
CX_SMOKE_OPENAI=1 task smoke
```

Google needs `GOOGLE_API_KEY`, and uses `google/gemini-3.8-flash`:

```sh
CX_SMOKE_GOOGLE=1 task smoke
```

## ChatGPT and Copilot (sign-in)

These need a sign-in, so they run on a cx home you name, not on a temp one and not on a copy: ChatGPT replaces the refresh token on use, so a copy would end the original sign-in. Read the [ChatGPT warning](providers.md#chatgpt) first. Sign in to the home once, with the file store instead of the Keychain:

```sh
export CX_SMOKE_HOME=$HOME/.cx-smoke
CX_HOME=${CX_SMOKE_HOME:?} CX_NO_KEYCHAIN=1 zig-out/bin/cx auth login chatgpt
CX_HOME=${CX_SMOKE_HOME:?} CX_NO_KEYCHAIN=1 zig-out/bin/cx auth login copilot
CX_SMOKE_CHATGPT=1 CX_SMOKE_COPILOT=1 task smoke
```

Models: `chatgpt/gpt-5.4-mini`; for Copilot `copilot/claude-haiku-4.5`, which uses its Messages API, and `copilot/gpt-5.4-mini`, which uses its Responses API.

If a test fails, rerun its turn on the same home to see the error:

```sh
CX_HOME=${CX_SMOKE_HOME:?} CX_NO_KEYCHAIN=1 zig-out/bin/cx ask --yes --model chatgpt/gpt-5.4-mini "Use the read tool to read README.md, then reply with only its first word."
CX_HOME=${CX_SMOKE_HOME:?} CX_NO_KEYCHAIN=1 zig-out/bin/cx ask --yes --model copilot/claude-haiku-4.5 "Use the read tool to read README.md, then reply with only its first word."
CX_HOME=${CX_SMOKE_HOME:?} CX_NO_KEYCHAIN=1 zig-out/bin/cx ask --yes --model copilot/gpt-5.4-mini "Use the read tool to read README.md, then reply with only its first word."
```

**Every `cx` command that uses this home needs both variables**, `cx auth logout` and a repeated sign-in too. Without `CX_HOME`, cx uses your real `~/.cx` and its sign-ins. Without `CX_NO_KEYCHAIN=1`, cx on macOS encrypts `auth.json` with a key from the Keychain the next time it saves, for example when it refreshes the ChatGPT token, and the smoke tests can no longer read it. `${CX_SMOKE_HOME:?}` stops the command when the variable is not set. If you signed in with `CX_CHATGPT_CLIENT_ID`, keep that set as well.

`$CX_SMOKE_HOME/auth.json` holds the tokens unencrypted (mode 0600). The sessions of these tests stay there too. Delete the directory when you are done; that does not revoke the tokens, which you do on the providers' sites (see [ChatGPT](providers.md#chatgpt) and [Copilot](providers.md#copilot)). `CX_SMOKE_HOME` must be an absolute path. Without one these tests fail instead of being skipped.

### Copilot's model list

`CX_SMOKE_COPILOT=1` also runs `smoke: copilot model list (ML R7)`. It starts `cx acp` on the same home, with `{"model":"copilot/gpt-4.1"}` in `CX_CONFIG_CONTENT`, and sends `initialize`. Then it sends `session/new` once a second, for at most 15 seconds, until the Copilot rows of the editor's model list differ from cx's built-in `copilot/` rows, in which models they are or in their order. That shows that cx read GitHub's answer to `GET https://api.githubcopilot.com/models`, so the field names cx reads are still GitHub's. It fails when no answer is taken in within 15 seconds, and also when GitHub's list is exactly cx's table, which is unlikely.

If it fails, open the terminal UI on the same home. When the list could not be read, a dim line says why:

```sh
CX_HOME=${CX_SMOKE_HOME:?} CX_NO_KEYCHAIN=1 zig-out/bin/cx --model copilot/gpt-4.1
```


## Google Cloud (Vertex AI)

Needs `GOOGLE_CLOUD_PROJECT` in the environment. `GOOGLE_CLOUD_LOCATION` is optional. The test uses `us`, the US multi-region, when it is not set; cx itself defaults to `global`, so set it to `us` when you rerun the command by hand. Not every region serves this model.

```sh
CX_SMOKE_GOOGLE_CLOUD=1 task smoke
```

Model: `google-cloud/gemini-3.8-flash`. The project needs the Vertex AI API enabled.

cx looks for credentials in this order (R6):

1. A cx OAuth refresh token from `cx auth login google-cloud`. This is not visible to the smoke tests, which use a temp `CX_HOME`. Signing in also needs cx's own OAuth client: `CX_GOOGLE_CLOUD_CLIENT_ID` and `CX_GOOGLE_CLOUD_CLIENT_SECRET` (or the `-Dgoogle-cloud-client-id`/`-Dgoogle-cloud-client-secret` build options). Use `cx auth login google-cloud --no-browser` on a machine without a browser.
2. The gcloud Application Default Credentials file, `$CLOUDSDK_CONFIG/application_default_credentials.json` or `~/.config/gcloud/application_default_credentials.json`. Create it with `gcloud auth application-default login`. This needs no cx OAuth client, so it is the simplest route for the smoke test.
3. `gcloud auth print-access-token`, from a logged-in gcloud (`gcloud auth login`) on `PATH`.

## Custom OpenAI-compatible provider

```sh
CX_SMOKE_CUSTOM=1 \
CX_SMOKE_CUSTOM_BASEURL=http://localhost:11434/v1 \
CX_SMOKE_CUSTOM_MODEL=llama3.1 \
task smoke
```

The test configures provider `smoke` through `CX_CONFIG_CONTENT`, a user-level layer that may set `provider.<id>.baseURL` (project config may not), and uses model `smoke/<CX_SMOKE_CUSTOM_MODEL>`:

```json
{"provider":{"smoke":{"baseURL":"<CX_SMOKE_CUSTOM_BASEURL>"}}}
```

A custom provider needs an API key. Set `SMOKE_API_KEY` if your server checks one. Otherwise the test puts a placeholder `apiKey` in the config, which keyless local servers such as Ollama ignore. The model must support tool calls. With `CX_SMOKE_CUSTOM=1` set, a missing `CX_SMOKE_CUSTOM_BASEURL` or `CX_SMOKE_CUSTOM_MODEL` is a failure.
