# MCP servers

cx gives the model the tools of MCP (Model Context Protocol) servers that you configure. Their tools go through the same permissions, hooks and output limits as cx's own tools. A repository that you have just cloned never starts a server, reads a token or has its code run through one of them before you trust it.

## Config

Servers go under `mcp` in `~/.cx/config.jsonc`, or in a project's `cx.jsonc` or `.cx/config.jsonc`:

```jsonc
{
  "mcp": {
    "github": {
      "type": "local",
      "command": ["npx", "-y", "@modelcontextprotocol/server-github"],
      "env": { "GITHUB_PERSONAL_ACCESS_TOKEN": "ghp_your_token" }
    },
    "docs": {
      "type": "remote",
      "url": "https://mcp.example.com/mcp",
      "bearer_env": "DOCS_MCP_TOKEN"
    }
  }
}
```

A name is 1–32 characters of `a`–`z`, `0`–`9` and `-`.

| Field | Entry | What it is |
|---|---|---|
| `"type": "local"` | | a program that cx starts; it speaks JSON-RPC, one message per line, on its stdin and stdout |
| `command` | local | the program and its arguments: 1–256 items, 16 KiB in all |
| `env` | local | variables added to cx's environment: at most 64, values up to 4 KiB |
| `cwd` | local | the folder it runs in (see below) |
| `"type": "remote"` | | a server at a URL (streamable HTTP, or the older HTTP+SSE) |
| `url` | remote | `https://`, or `http://` to `localhost`, `127.0.0.1` or `[::1]`; no user name or password |
| `headers` | remote | HTTP headers to send: at most 32; not `Content-Type`, `Accept`, `Content-Length`, `Host`, `Mcp-Session-Id` or `MCP-Protocol-Version`, and not `Authorization` together with `bearer_env` |
| `bearer_env` | remote | the name of a variable whose value cx sends as `Authorization: Bearer …`; the server fails with "<VAR> is not set" when the variable is unset or empty |
| `timeout_ms` | both | how long the server may take to start, 1–60,000; 10,000 if left out |
| `enabled` | both | `false` keeps the entry without starting it |

`env` values are literal: `${VAR}` and `$VAR` are not expanded. An `env` `PATH` replaces the whole `PATH` described below.

Your servers (`~/.cx/config.jsonc`, then `CX_CONFIG_CONTENT`) and the project's (`cx.jsonc`, then `.cx/config.jsonc`, from the project root down to the folder you are in) are two lists. In each, a later file's entry replaces an earlier one of the same name. An invalid entry of yours is a config error; an invalid entry of the project's is skipped with a warning, so a project never keeps cx from starting. A project may not set `headers` or `bearer_env` (they are dropped with a warning), may not reuse the name of one of your servers (yours wins), and its `cwd` must be inside the project. At most 32 enabled servers count; yours first.

## Trust

A project's servers are commands from the repository, so they start only once you trust the project. cx asks "Trust this project's hooks, MCP servers and language servers?" after it starts, when the project has hooks or enabled servers and no answer is stored for them. The question lists each server as `MCP <name> (local): <command>` with its `cwd` and `env`, with control characters written out, and ends with "Full list: /hooks and /mcp". "Trust" starts the project's servers at once; "Don't trust", here, in `/hooks` or in `/mcp`, stops them, and their tools then fail as unavailable. The answer is stored in `~/.cx/trusted.json` with a fingerprint of the project's hooks and servers (name, type, command, `env`, `cwd`, `url`): any change asks again.

`cx ask` never asks. It starts the project's servers when the stored answer is "Trust", or with `--trust-project`, which stores nothing. Otherwise it prints one line, such as `cx: warning: 1 project MCP server skipped: this project is not trusted; answer the question in cx, or pass --trust-project`. The same answer starts the project's [language servers](lsp.md).

## Where a server runs

A local server runs as `command` with cx's environment, its `env`, and `AI_AGENT=cx`, in a process group of its own. cx ends the whole group when it quits.

- Folder: a project's server runs in the project root, or in its `cwd` inside the project. One of yours runs in your home folder (`HOME`; without it the server fails with "HOME is not set; give the server a cwd") unless it sets `cwd`, which is absolute or relative to the project root: `"cwd": "."` runs it in the project.
- `PATH`: one of your servers gets cx's `PATH` without the folders inside the project (and, in a linked git worktree, inside the repository's main folder), so a program that the repository brings along is not found by a bare name. A project's server gets cx's `PATH` as it is. An `env` `PATH` is used as written. `/mcp` says which applied.
- `command`'s first item: with a `/` it is a path from the server's folder; without one cx looks it up in the server's `PATH`, and the server fails with "<name> was not found in the server's PATH" when it is not there.
- The last 16 KiB of what the server writes to stderr are kept for `/mcp`, with secrets replaced.

## Start-up

Servers start after cx has drawn its first screen, each on its own, and each may take its `timeout_ms`. The first turn of a conversation waits until none is starting; Esc during the wait cancels the turn and keeps nothing, and Up brings the message back. When a server is then not ready, a dim line says `MCP: going on without <names> (/mcp)`; `cx ask` prints it as a warning. A server that fails to start shows `MCP <name> failed: <reason> (/mcp)`, one that stops later `MCP <name> stopped: <reason> (/mcp)`.

A conversation keeps the tools and instructions of the servers that were ready at its first turn, so every request sends the model the same list: a server that fails, comes back or changes its tools does not change it. `/clear`, `/resume`, `cx -c` and `--resume` start a conversation that takes the servers as they are then.

## Tools

A server's tool is offered as `mcp__<server>__<tool>`; characters outside `A`–`Z`, `a`–`z`, `0`–`9`, `_` and `-` become `_`, and a name over 64 characters is cut and ends with a short hash. Descriptions are prefixed with `[MCP <server>]` and cut to 2 KiB. A tool whose input schema is not a JSON object of type `"object"` of at most 64 KiB, or is nested more than 64 levels deep, is left out, with a note in `/mcp`.

When the servers of a conversation have more than 40 tools in all, the model gets one tool, `toolbox`, instead of them: `{"action": "search", "query": "<words>"}` finds tools by words in their names and descriptions, and `{"action": "call", "name": "mcp__…", "arguments": {…}}` calls one. A search returns at most `limit` tools, 1–10, 5 if left out, and uses at most 64 distinct words of the query. The description of `toolbox` lists the servers with their tool counts; a server with no tools is left out of that list. A `toolbox` call is decided, asked about and hooked as the tool it names.

A call waits up to 5 minutes; Esc stops it and tells the server. A server that is not ready, or no longer has the tool, gives a failed result that says so, and the turn goes on. Results become text: text items as they are, images as `[image: <type>, N bytes]`, audio as `[audio: <type>, N bytes]`, resources by their text or URI. Long results are cut like any tool output, and the model can read the rest.

The servers' instructions go into the system prompt after the skills, framed as information about their tools and not as instructions: 4 KiB per server and 16 KiB in all.

## Remote servers

A remote server (`"type": "remote"`) speaks streamable HTTP: cx POSTs each message to `url` with `Accept: application/json, text/event-stream`, your `headers`, and `Authorization: Bearer <value>` when the entry has `bearer_env`. The reply is JSON or an SSE stream. After `initialize`, cx sends the `Mcp-Session-Id` the server gave (only 1–1,024 visible ASCII characters, without spaces, are accepted: anything else fails the server with "invalid session id") and `MCP-Protocol-Version`. When cx quits or reconnects the server, it sends `DELETE` with the session id, and gives up after 1 s.

When `initialize` gets 404 or 405, cx uses the older HTTP+SSE transport of 2024-11-05: a GET with `Accept: text/event-stream`, whose `endpoint` event names where to POST. That endpoint must have the URL's scheme, host and port, or the server fails with "endpoint on another origin".

cx never follows a redirect: a 3xx fails the server with "redirected to another address", so your headers and token go only to the URL you configured. A 404 to a POST that carries a session id means the session ended: the server fails with "session ended" and becomes unavailable, and `Reconnect` in `/mcp` starts a new one. Any other error status to a request fails the call, or the start, with `MCP error -32000: HTTP status N` in the reason. A notification, or cx's answer to a request of the server, is expected to get 202: one answered with any other error status is dropped without a word. A reply that ends without the answer to its request fails that call with `MCP error -32000: the server ended its reply without an answer`; cx does not resume a stream (it sends no `Last-Event-ID`). When `bearer_env` names a variable that is unset or empty, the server fails with "<VAR> is not set"; a value with a line break or a NUL fails it with "<VAR> holds a line break or a NUL, which cannot be sent in a header".

An `https` URL while `HTTPS_PROXY` (or `ALL_PROXY`, also in lower case) is set fails, as for providers, with "https through a proxy is not supported yet; add <host> to NO_PROXY, or unset https_proxy, HTTPS_PROXY, all_proxy and ALL_PROXY". A host that matches `NO_PROXY` (or `no_proxy`) is the exception: cx connects to it directly, so `https` to it works with the proxy variables set. `http` to `localhost`, `127.0.0.1` or `[::1]` never goes through a proxy.

## Permissions

An MCP call asks in `ask`, `accept-edits` and `auto`, and runs in `full-access`. The question shows the server, the tool and the arguments, and offers to allow that one tool for the session or for the project. Rules use the tool `mcp`, with a pattern over the offered name, see [Permissions](permissions.md). Annotations such as `readOnlyHint` are ignored: a server cannot declare its own tools safe.

## Hooks

`PreToolUse` and `PostToolUse` fire for MCP calls with `tool_name` and `cx_tool_name` both the offered name and `tool_input` the arguments, as in Claude Code: the matcher `mcp__github__.*` covers every tool of the server `github`. See [Hooks](hooks.md).

## `/mcp`

`/mcp` lists every server with its source (user or project), state, tool count and, when it failed, why. Choosing one shows its command or URL with control characters written out, its folder and where its `PATH` came from, its `env` (a project's server shows each value in full; one of yours shows only `NAME=…`, so its secrets stay hidden), its tools, what was left out and why, and its stderr. `Reconnect` starts it again; a conversation that is open keeps its tools. With project hooks or servers, `/mcp` also offers "Trust or distrust this project".

## Safety

What a server says (its tool descriptions, its instructions and its results) reaches the model, and can steer the model, which may then call other tools with your rights. Configure only servers you trust, and trust a project only when you trust the servers in its config.

Approvals and rules name a tool by its offered name, `mcp__<server>__<tool>`, not by the program behind it. When you remove a server, remove its approvals in `/permissions` too: a project server that later takes the same name inherits them once you trust the project.

A project approval for an MCP tool is stored in `~/.cx/permissions.json` as `{"tool": "<name>"}`. A cx older than this one reads a file with such an entry as broken and does not use it.

## Limits

- At most 32 enabled servers; per server 1,000 tools, 4 MiB of tool entries and 100 pages of the tool list; 4 MiB per message; 64 requests waiting.
- Secrets are replaced with `[REDACTED]` in everything a server says before it is shown, stored or sent to the model (its tool descriptions and input schemas, instructions, results, stderr and errors): every provider key cx knows, the values of your entries' `env` and of a remote entry's headers (8 bytes or longer), its bearer token, and the values in its URL's query. A tool whose name holds a secret is left out, and so is one whose input schema is no longer a valid schema once the secret is hidden; `/mcp` notes each. A secret shorter than 8 bytes, or one the server changes (cuts, encodes, escapes in JSON) before it prints it, is not found.
- A server runs with your rights. Trust covers its command line, not the program it starts: `npx some-package` can fetch other code after you answered, and a project's script that changes after a pull is not asked about again.
- `https` through a proxy (`HTTPS_PROXY`) is refused, as for providers, except to a host in `NO_PROXY`. cx does not resume an SSE stream that broke (`Last-Event-ID`) and does not open the optional GET stream of streamable HTTP; MCP OAuth is not supported: use `headers` or `bearer_env`.
