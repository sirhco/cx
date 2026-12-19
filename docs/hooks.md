# Hooks

Hooks are your own commands that cx runs at fixed points of a session: when a session starts, when you send a message, before and after each tool call, before a compaction, when the model finishes (also in a child of the `task` tool), and when cx waits for you. They use Claude Code's format: a hook script written for Claude Code works in cx.

## Where they go

`hooks` in a config file. Yours: `~/.cx/config.jsonc`, then `CX_CONFIG_CONTENT`. The project's: `cx.jsonc`, then `.cx/config.jsonc`, in each folder from the project root down to the current one.

```jsonc
{
  "hooks": {
    "PreToolUse": [
      {"matcher": "Bash", "hooks": [{"type": "command", "command": "./scripts/check-command.sh", "timeout": 10}]}
    ],
    "SessionStart": [
      {"hooks": [{"type": "command", "command": "cat NOTES.md"}]}
    ]
  }
}
```

Each event holds a list of groups. A group has an optional `matcher` and a list of `hooks`. Only `"type": "command"` runs; other types are skipped with one warning. `timeout` is in seconds, from 1 to 600; the default is 60.

A mistake in your hooks is a config error, and cx does not start. A mistake in the project's hooks skips the whole entry it is in: the group, or the event when its value is not a list (and all of the file's hooks when `hooks` is not an object). Each file gets one warning that names it, the number of entries skipped and the first mistake. A project never stops cx from starting.

### Matchers

A `matcher` is a regular expression (the dialect of cx's `grep` tool) that must match the whole tool name. It matches when it fits either Claude Code's name or cx's name of the tool. No matcher, `""` and `"*"` match every tool. Only `PreToolUse` and `PostToolUse` use matchers.

| cx | Claude Code | `tool_input` fields that change name |
|---|---|---|
| `shell` | `Bash` | `timeout_ms` → `timeout` (still in ms), `background` → `run_in_background` |
| `read` | `Read` | `path` → `file_path` |
| `write` | `Write` | `path` → `file_path` |
| `edit` | `Edit` | `path` → `file_path` |
| `glob` | `Glob` | |
| `grep` | `Grep` | `include` → `glob`, `case_insensitive` → `-i` |
| `web_fetch` | `WebFetch` | |
| `web_search` | `WebSearch` | |
| `todo` | `TodoWrite` | |
| `skill` | `Skill` | `name` → `skill` |
| `task` | `Task` | `agent` → `subagent_type` |

Other fields keep cx's names. Tools that are not in the table (`apply_patch`, `question`, `read_tool_result`) use cx's name and fields. Every tool payload also has `cx_tool_name`. An MCP tool has its offered name `mcp__<server>__<tool>` as both names and its arguments unchanged as `tool_input`, so `mcp__github__.*` matches every tool of the server `github` ([MCP servers](mcp.md)).

## Events

| Event | When | What cx reads from it |
|---|---|---|
| `SessionStart` | before the first turn of a session: a new one, the first after `/clear`, after `/resume`, `cx -c` or `cx -r`, and every `cx ask` run. `source` is `startup`, `resume` or `clear`. | added context |
| `UserPromptSubmit` | each message you send, before it is stored. `prompt` is your text, with a `/<skill>` already expanded. | a block, added context |
| `PreToolUse` | each tool call, before the permission decision. `tool_name`, `tool_input`, `tool_use_id`. | `deny`, `ask` or `allow` |
| `PostToolUse` | each call that ran, after its result was capped. Also `tool_response`: `{"content": <what the model gets>, "status": "ok" or "failed"}`. | a block or added context: text appended to the result |
| `PreCompact` | before each compaction. `trigger`: `manual` for `/compact`, else `auto`; `custom_instructions`: the `/compact` text or `""`. | nothing: it never stops a compaction |
| `Stop` | the model finished the turn (not after an error, Esc or a `continue: false`). `stop_hook_active` is true when the turn already went on because of Stop. | a block |
| `Notification` | cx waits for you in the interactive UI: a permission question or the `question` tool. `message` is `cx needs your permission to use <tool>` for a permission question, and the question's first line for the `question` tool. The hook is stopped once you answer. It never fires in `cx ask`, which never waits for you. | nothing: cx asks without waiting for it, and a Notification hook that fails shows nothing |

`SubagentStop` fires where `Stop` would fire, but in a child of the `task` tool, which fires no `Stop`, `SessionStart` or `UserPromptSubmit`. It has `stop_hook_active`, `parent_session_id` and `agent`, and its `session_id` and `transcript_path` are the child's. A block sends the child back with your text, at most 3 times a turn; `continue: false` ends the child. A child's `PreToolUse` and `PostToolUse` fire with the child's session. To hooks, `task` is `Task`, and its `agent` argument is `subagent_type`; `cx_tool_name` stays `task`.

Every payload has `session_id`, `transcript_path` (the session log), `cwd`, `hook_event_name` and `permission_mode` (cx's mode name). A payload is at most 1 MiB: the longest strings in `tool_input`, `tool_response`, `prompt`, `custom_instructions` and `message` are cut, with `…[cut N bytes]`, until it fits; when cutting cannot make it fit, such a value is replaced by `"…[cut: too large]"`. Any other string field over 4 KiB (such as a very long `tool_use_id`) is cut to 4 KiB the same way.

## How a hook runs

- `/bin/sh -c <command>` in the project root, in its own process group, with cx's environment plus `AI_AGENT=cx`, `CX_PROJECT_DIR` and `CLAUDE_PROJECT_DIR` (both the project root).
- The payload, JSON, on stdin. cx reads at most 64 KiB of stdout and 64 KiB of stderr.
- On timeout or Esc the process group is killed. Programs of the group still running 200 ms after the hook itself ended are killed too: to leave one running, start it in a new session (`setsid`, or `nohup … &`).
- The hooks of one event run at the same time, at most 16 at once: more run in waves of 16. The same command string runs once. After Esc no more hooks start.
- Hooks never run while a session is loaded, and a hook that fails never fails a turn or cx's start.
- Hooks make no network calls of their own; your command does whatever it does.

## What a hook says

| Exit | Meaning |
|---|---|
| 0 | go on. Stdout that is a JSON object is read (below). Other stdout is added context for `SessionStart` and `UserPromptSubmit`, and ignored for the rest. Stdout over 64 KiB makes the hook a failed hook (the warning below): none of its stdout is read, as JSON or as text. |
| 2 | block. Stderr is the reason, or "blocked by hook" when it is empty. |
| other, a signal, a timeout, or a start that failed | go on, with a warning `hook <Event> (<source>): <why>`: a dim line in the UI, and `cx: warning: hook <Event> (<source>): <why>` on stderr in `cx ask`. The warning is not written to the session log. |

JSON fields:

- `continue: false`, with `stopReason`: for `UserPromptSubmit` a block; for `PreToolUse`, `PostToolUse`, `Stop` and `SubagentStop` the turn (in a child, the child's) ends once the step's results are stored (`stopped by hook: <stopReason>`); for the other events it is ignored with a warning.
- `systemMessage`: shown to you, dim (`hook: <message>`; in `cx ask`, `cx: hook: <message>` on stderr).
- `decision: "block"` with `reason`: a block (`UserPromptSubmit`, `PostToolUse`, `Stop`, `SubagentStop`).
- `hookSpecificOutput.additionalContext`: added context (`SessionStart`, `UserPromptSubmit`, `PostToolUse`).
- `hookSpecificOutput.permissionDecision` (`allow`, `deny`, `ask`) with `permissionDecisionReason`, or the older `decision: "approve"` or `"block"` (`PreToolUse`):
  - `deny`: the call does not run, and the model gets `denied by hook: <reason>`.
  - `ask`: the call asks you, even when a rule or an approval would allow it (a "deny" rule still denies first). The prompt says `a hook asks (<source>)` and offers only a one-time Allow or Deny. `cx ask --yes` runs it unless it is also dangerous or unverified; without `--yes` it is denied, with exit code 2.
  - `allow` from one of your hooks approves this one call, as an approval would: "deny" rules, the project's "ask" rules, dangerous commands and unverified targets still count. From a project hook, `allow` counts for nothing.
- `updatedInput` is ignored, with one warning per session. `suppressOutput` and other fields are ignored.

When several hooks answer one event, a block or a deny wins, then ask, then allow. Reasons and added context are joined in config order, yours first.

Hook output is data, not authority: it never changes your config, mode, rules or approvals, and a project hook's `allow` approves nothing. Text from hooks that reaches the model is wrapped as `<hook_output event="…">…</hook_output>`, at most 16 KiB per event, and stored with the message, so a resumed session sends the same request. The transcript shows what you typed and a dim line `hook added context (N bytes)`. A `Stop` or `SubagentStop` block's reason goes to the model as a message of its own, and the turn goes on, at most 3 times in one turn (each child's turn counts its own); a fourth block is ignored with a warning.

## The project's hooks and trust

A project's hooks are commands from the repository, so they run only once you trust them. Your own hooks always run.

In the interactive UI, after it starts, cx asks "Trust this project's hooks, MCP servers and language servers?" when the project has hooks, MCP servers or language servers and no answer is stored for them; the same answer covers all three ([MCP servers](mcp.md), [language servers](lsp.md)). It lists each hook's event, matcher and command (the matcher on one line, the first two lines of each command, each cut at 200 bytes with "…", at most 10 hooks, then "+N more"), and ends with "Full list: /hooks and /mcp": a cut command can hide what comes after the cut, such as a line padded with spaces, so read the full commands in `/hooks` before you trust them. `/hooks` shows every command whole, every line of it, wrapped on the screen. In both, control characters in a command, matcher or file name are written out (an escape shows as `\x1b`), and tabs inside a line show as spaces, so a terminal sequence cannot hide part of a command. "Don't trust" is the chosen answer when the question opens, and Enter answers only a moment after the question is shown and after your last keystroke, so a message you were typing when it opened cannot answer it; letters you type go to your message. A message you typed meanwhile waits for the answer. "Trust" and "Don't trust" are stored in `~/.cx/trusted.json` with a fingerprint of the hooks: a changed event, matcher, command or timeout, or a changed order, makes cx ask again. Trust covers the command strings only, not the files they run: a command such as `./scripts/hook.sh` keeps its fingerprint when the script's contents change (after a pull, say), and cx does not ask again. Trust a project's hooks only as far as you trust what its scripts may become. Esc leaves the question without an answer: the hooks do not run, and cx asks at the next start. `/hooks` lists every hook (file, event, matcher, command, timeout) and whether it runs, and changes the answer; the change counts from the next hook that fires.

`cx ask` never asks. It runs the project's hooks when the stored answer is "Trust", or with `--trust-project`, which stores nothing. Otherwise it prints one warning line with the number of hooks, MCP servers and language servers it skipped, such as `cx: warning: 1 project hook skipped: this project is not trusted; answer the question in cx, or pass --trust-project`. When a `UserPromptSubmit` hook blocks the prompt, `cx ask` prints the reason and exits with code 2, without a request to the model.

`trusted.json` keeps at most 1,000 projects and 1 MiB; the oldest answers go first. A broken file counts as no answers, with one warning, and is replaced at the next answer. Tools cannot change it, its lock `trusted.lock` or its temp files.

## Limits

| What | Limit |
|---|---|
| Hooks per list (yours, the project's) | 100; the project's surplus is skipped with one warning, yours is a config error |
| A command | 4 KiB |
| Timeout | 1 to 600 s, default 60 |
| Stdout, stderr read | 64 KiB each |
| Payload | 1 MiB |
| Hook text for the model | 16 KiB per event |
| Stop and SubagentStop continues | 3 per turn |
| `trusted.json` | 1,000 projects, 1 MiB |
