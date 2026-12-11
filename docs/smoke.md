# Live smoke tests

`task smoke` runs one live round-trip per provider whose flag is set. With no flag set every test is skipped and the task exits 0. The smoke tests are never part of `task ci`, because they need real credentials and the network.

Build first (`task build`); `task smoke` runs `zig-out/bin/cx`.

Each test makes a temp git repo holding a `README.md` with `Zebra stripes are unique.` and runs:

```sh
cx ask --yes --model <model> "Use the read tool to read README.md, then reply with only its first word."
```

It passes when cx exits 0, the session log has a `read` tool call, and stdout contains `Zebra`.

## Environment

The child process gets a temp `CX_HOME` and `CX_NO_KEYCHAIN=1`, so credentials stored with `cx auth login` in your real `~/.cx` or Keychain are not used, and the real `~/.cx` is never written. Only these variables are copied from your environment: `PATH`, `HOME`, `ANTHROPIC_API_KEY`, `SMOKE_API_KEY`, `GOOGLE_CLOUD_PROJECT`, `GOOGLE_CLOUD_LOCATION`, `CLOUDSDK_CONFIG`. `HOME` is copied so gcloud and its ADC file are found.

On failure a test prints only cx's exit code, never its output or environment, which can hold keys. Rerun the `cx ask` command above by hand to see the error.

## Anthropic

```sh
export ANTHROPIC_API_KEY=...
CX_SMOKE_ANTHROPIC=1 task smoke
```

Model: `anthropic/claude-haiku-5-5`.

## Google Cloud (Vertex AI)

```sh
export GOOGLE_CLOUD_PROJECT=my-project     # required
export GOOGLE_CLOUD_LOCATION=us-central1   # optional; defaults to global
CX_SMOKE_GOOGLE_CLOUD=1 task smoke
```

Model: `google-cloud/gemini-2.5-flash`. The project needs the Vertex AI API enabled.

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

A custom provider needs an API key. Set `SMOKE_API_KEY` if your server checks one. Otherwise the test puts a placeholder `apiKey` in the config, which keyless local servers such as Ollama ignore. The model must support tool calls.
