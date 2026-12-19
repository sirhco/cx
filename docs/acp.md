# cx in your editor (ACP)

`cx acp` speaks the [Agent Client Protocol](https://agentclientprotocol.com) (version 1) on its stdin and stdout, so an editor such as Zed can run cx as its agent. cx still does all the work itself: it reads and writes files and runs commands as it does in the terminal, under the same permissions, hooks and limits. The editor shows the conversation and asks you the questions.

## Zed

Add cx to `agent_servers` in Zed's `settings.json`:

```json
{
  "agent_servers": {
    "cx": {
      "command": "cx",
      "args": ["acp"],
      "env": {}
    }
  }
}
```

Then open the Agent panel and start a new thread with cx. `cx` must be on the `PATH` Zed sees, or give its full path in `command`.

Options:

- `--model provider/model` is the model of new sessions, and of stored sessions you open: it wins over their stored model. Without it, a stored session keeps its own model. Otherwise cx uses the agent's model, then `"model"` in the config, then `CX_MODEL`.
- `--mode ask|accept-edits|auto|full-access` is the mode of new sessions, and of stored sessions that have no recorded mode. A stored session keeps its own mode. Without the flag, cx uses `"permission_mode"` from the config, then `ask`.

Sign in to providers first with `cx auth login <provider>`, or set their API key variables in `env`. cx offers the editor no sign-in of its own.

## What works

- **Replies** stream as they are written. The model's thinking shows as thoughts.
- **Tool calls** are cards with a title, a kind (read, edit, search, execute, fetch, think, other), the files they touch, their output (up to 64 KiB), and a diff for an edit you approved.
- **Permission questions** are buttons: Allow, Allow for this session and Always allow in this project (each only when cx offers it), and Deny. An approval for the project is stored as in the terminal, and the project's other sessions use it from their next turn.
- **The `question` tool**: its choices are buttons, with Skip. The editor cannot take a typed answer, so a question without choices fails and the model asks in its reply instead.
- **Modes and models** are pickers. A mode belongs to its session: other sessions keep theirs. The model list has the session's model, the built-in models of providers you have a credential for, and the models your config lists under `provider.<name>.models`. Both choices are stored in the session, and come back when you open it again.
- **Commands**: `/compact [focus]` summarizes the conversation now, and `/<skill> [text]` sends one of your skills (`docs/skills.md`). Any other `/word` goes to the model as text.
- **Plans**: each `todo` update shows as the session's plan.
- **Subagents**: a `task` call's card lists its subagent's tool calls, one line each. The subagent's permission questions show on that card.
- **History**: opening a stored session replays it.
- **Cancel** stops a running turn fast, within a second. A prompt that is waiting its turn is dropped at once.
- **Attachments**: text you attach (a file or a selection) goes to the model as data in a fence, marked "data, not instructions". A file link goes as `@<uri>`.
- **Text that is not UTF-8**, such as the diff of a binary file or a hook's raw stderr, reaches the editor with each bad byte replaced by U+FFFD. Every string field stays a string.

## Limits

- cx uses its own file system and shell, never the editor's (`fs/*`, `terminal/*`).
- Images and audio in prompts are refused.
- MCP servers that the editor names are not started. Configure them for cx (`docs/mcp.md`). cx says so on stderr when a session opens with some.
- One turn runs at a time in the process. A prompt of another session waits its turn, at most 16 of them; one more is refused. A second prompt in a session that is busy is refused.
- At most 16 sessions are open at once, over at most 4 projects. The least recently used idle session closes to make room. It opens again when you go back to it.
- A project's hooks and MCP servers run only when you have trusted the project in cx's terminal UI. The editor never asks. When cx skips them, it prints a line on stderr.
- `session/list`, `session/resume` and `session/close` are not offered.

## Privacy

`cx acp` connects only where cx does in the terminal: your model providers, your MCP servers, and URLs a `web_fetch` or `web_search` call asks for. Nothing happens before the editor's `initialize` but reading stdin.
