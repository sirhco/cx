# The interactive UI

`cx` in a terminal opens it. It needs a model: set `model` in `~/.cx/config.jsonc`, start with `--model provider/model`, or choose one with `/model`. `cx -r <id>` continues a given session; cx prints the id when you leave. `cx -c` continues the project's session that you used last: the one `/resume` lists first.

cx does not take over the screen. Finished replies and tool results are ordinary terminal output, so scrolling, searching and copying work as always. Only the last lines change: what the model does now, the text you type, and a footer with the model, the agent, the permission mode, how full the context is, and the estimated cost, or the tokens when there is no price.

The window needs at least 20 columns and 6 rows. A few terminals, such as xterm and the Linux console, do not re-wrap their lines when the window gets narrower. There, some finished lines can disappear from the screen. The session still has them.

Without a terminal, or with `TERM=dumb`, `cx` prints its help, and with `-c`, `-r` or `--model` an error. Use `cx ask` in scripts.

## Keys

| Key | What it does |
|---|---|
| Enter | sends the message. While a turn runs, one message can wait for its end. |
| Alt-Enter, Ctrl-J, Shift-Enter | starts a new line. Not every terminal reports Shift-Enter. |
| `@` | completes the names of project files. Tab or Enter chooses, Esc closes the list. |
| Up, Down | at the first and last line, earlier messages of this session |
| Ctrl-A, Ctrl-E | start of the line, end of the line |
| Ctrl-W, Ctrl-U, Ctrl-K | delete a word, delete to the start of the line, delete to its end |
| Shift-Tab | goes to the next permission mode: `ask`, `accept-edits`, `auto`, and back to `ask`. It never leads to `full-access`, and does nothing while a prompt or a list is open. |
| Esc | stops the turn. A waiting message comes back into the composer. While an `@` list is open, the first Esc only closes the list, and the second one stops the turn. |
| Ctrl-C | stops the turn; without one, it clears the text; twice within 2 seconds with no text, it quits |
| Ctrl-D | quits when the composer is empty and no turn runs |
| Ctrl-O | prints the whole output of the last tool, up to 8 MiB |

A paste never sends a message. If the end of a paste gets lost, cx says so, and Ctrl-C ends the paste and keeps its text.

## Commands

| Command | What it does |
|---|---|
| `/model` | a list of the models you can use: the current one, the built-in models of each provider you have a credential for, and the models your config lists under `provider.<id>.models`. It is the same list as the editor's (`cx acp`). cx makes it once while it starts, so a provider you sign in to elsewhere appears after a restart. `/model provider/model` takes any model, also one that is not in the list |
| `/mode` | a list of permission modes; `/mode auto` sets one, see [Permissions](permissions.md) |
| `/agent` | a list of the primary agents; `/agent plan` chooses one for the next turns, see [Agents](agents.md) |
| `/permissions` | shows the mode, rules and approvals, and removes an approval |
| `/hooks` | lists every hook and whether it runs, and trusts or distrusts this project's hooks; see [Hooks](hooks.md) |
| `/skills` | lists the skills, and the shadowed and skipped ones with the reason; see [Skills](skills.md) |
| `/mcp` | lists the MCP servers with their state, shows one (command, folder, tools, stderr), reconnects it, and trusts or distrusts this project; see [MCP servers](mcp.md) |
| `/<skill> [text]` | sends the skill's instructions and your text; the transcript shows what you typed |
| `/compact` | replaces the older part of the conversation with a summary now; `/compact text` tells the summary what to keep in view |
| `/clear` | starts a new session |
| `/resume` | a list of the project's other sessions, at most the 50 used last |
| `/cost` | tokens and estimated cost per model |
| `/help` | commands and keys |
| `/quit` | quits |

To send a message that starts with `/`, type `//`.

In the lists, type to filter, and choose with the arrow keys and Enter or Tab. Enter and Tab choose only a row that you have seen: when you press them before the list is on the screen, nothing is chosen. Esc closes the list. A paste goes into your draft, not into the list.

`/model`, `/agent`, `/compact`, `/clear` and `/resume` do not work while a turn runs. `/clear`, and choosing a session with `/resume`, stop background jobs and end the approvals of the session. The mode stays. Files that the model has read count as not read, so it must read them again before it can change them. Text that you typed and did not send is kept: in the composer, or with the Up key.

With a Copilot sign-in, the `/model` list changes once GitHub has said which Copilot models your account can use. A list that is open then is rebuilt in place and keeps what you typed. If GitHub does not answer, a dim line says why, and the list keeps cx's built-in Copilot models. See [Providers](providers.md#copilot).

Costs are estimates from list prices that are part of cx. Models without a price, and subscriptions, show tokens only.

## While a turn runs

The row above the composer says what the turn does and how long it has run: `• thinking · 1m 12s · 4.5k tokens`. What it does is `waiting for the model`, `thinking`, `writing`, `compacting…`, or when and why the request is tried again. The time counts from the start of the turn, also while cx compacts or tries again: seconds under a minute (`12 s`), then minutes (`1m 12s`), then hours (`1h 02m`). The tokens are the input and output tokens of the turn's model requests, a compaction's too; they show once there are some. While a permission prompt, a question or a list (such as the one `/model` opens) is open, it takes the place of this row and of the tools' rows.

Each tool that runs has its row under it, with its own seconds: `  • shell  zig build test  3 s`. A command or path that does not fit continues on a second, indented row that starts with `↳`, and what does not fit there ends in `…`. A running `task` has one more row under its own: the last call it finished. When the window has fewer than 10 rows for this, each tool gets one row, and a task's last call is not shown. When the tools do not all fit, the last row says `+ 2 more running`. The composer and the footer keep their rows.

When a call ends, its card says how it went: `✓ edit  src/foo.zig  +42 −7  (12 ms)`. The summary between the path or command and the time is cx's own, made only from numbers: the lines that `edit`, `write` (`new, +12` for a new file) and `apply_patch` (`2 files +12 −3`) added and removed, the lines that `read` returned (`120 lines`, `binary`, `empty`), the matches of `grep` and the files of `glob` (with `, stopped` when a limit cut the search short: `no matches, stopped`), how a command ended (`exit 0`, `killed`, `timed out`) or what a background job does (`job 2 started`, `job 2 running`, `job 2 exit 0`, `job 2 killed` by a signal, `job 2 stopped`), and the status and size of a `web_fetch` (`200 · 34 KB`; the size is what cx read, at most the call's `max_bytes`). A call that failed, was denied or was stopped has none, and neither do MCP tools, `todo`, `question`, `skill` and `task`. The summary is not sent to the model and not written to the session. A file over 1 MiB, or a call over 8 MiB in all, gets no diff on its card, but its summary still counts the lines. In a narrow window the path or command is cut first, then the summary.

A turn that ran a tool ends with one grey line: `done in 1m 12s · 3 tools · 2 files changed +12 −3 · 4.5k tokens · $0.0400`. A stopped turn says `stopped after`, a failed one `failed after`. A part with nothing to count is left out, and so is the cost when one of the turn's models has no price. A `task` counts as one tool. The files are the distinct files that edits, writes and patches changed, with the lines they added and removed; a move changes two, the file it removes and the one it writes, and its lines are those of its card's diff.

## Project hooks

When the project has hooks, MCP servers or language servers that you have not answered for, cx asks "Trust this project's hooks, MCP servers and language servers?" right after it starts, and lists them, with control characters written out (`\x1b`) so that a terminal sequence cannot hide part of a command. The question shows the first two lines of each command, cut at 200 bytes; `/hooks` shows every command whole. "Don't trust" is chosen at first, and Enter answers only a moment after the question is shown and after your last keystroke. Messages you type meanwhile wait for the answer. Trust covers the commands, not the scripts they run: a changed script is not asked about again. Esc leaves the question open for next time: the hooks do not run. `/hooks` changes the answer later. Lines about hooks, such as `hook added context (N bytes)` or a hook's warning, are dim. See [Hooks](hooks.md).

## MCP servers

MCP servers start after the first screen is drawn. The first message of a conversation waits until none is starting; Esc stops the wait, and Up brings the message back. A server that fails or stops shows one dim line, such as `MCP github failed: no answer within 10000 ms (/mcp)`. The permission question for an MCP tool shows its server, its tool and its arguments. See [MCP servers](mcp.md).

## Agents

`cx --agent plan` starts with an agent; `/agent` changes it between turns. The footer shows it after the model, and `-c`, `-r` and `/resume` bring back the agent of the session. Definitions that cx skipped are dim lines at start. After the first turn of a new session, the title agent names the session; the turn shows as running until it has (at most 15 seconds, or Esc). See [Agents](agents.md).

A `task` call shows as one card: `✓ task  Find auth code · explore  (12.4 s)`. While it runs, its child's last finished call shows under its row. When it ends, the card lists the child's finished calls (the last 20, after `… N earlier`) and an end line: `done · 7 tool calls · 12.4 s`, or `step limit`, `cancelled`, `failed: <reason>`. The child's text is not shown; its last message is the task's result for the model. A child's permission question starts with its label, `explore · Find auth code: Allow shell?`, and its tokens count in `/cost` under its model.

## Compaction

When a conversation gets too long for the model, cx compacts it before the next request: the older part is replaced by a summary that a small model of the same provider writes (Claude Haiku, GPT mini, Gemini Flash), and the last two turns stay as they are. Everything you wrote is kept word for word at the top of the summary; when that alone is too long, the oldest of your messages are left to the summary, and it says how many. Long tool outputs of the summarised part are kept on disk, and the model can read them again. While cx compacts, the status line says "compacting…", and afterwards one grey line says how many tokens the conversation had before and has now, and which model wrote the summary. The footer's context figure then shows the new size. If no summary can be written, cx drops the old tool outputs instead and says why; when there are none to drop, it says why and the conversation stays as it was (a turn that needed the room then ends with an error). Esc stops a compaction and leaves the conversation as it was.

cx also compacts once when the provider says the conversation is too long, and sends the request again; at most three times in one turn. `/compact` compacts between turns, also when automatic compaction is off. The session log keeps everything: a resumed session goes on from the same summary. The summary's tokens count in `/cost` under the model that wrote it.

## Permission prompts

What runs without a question depends on the mode, your rules and your approvals: see [Permissions](permissions.md). In the mode `ask`, reading and searching in the project does. Some files are closed to the file tools in every mode, without a question: in `~/.cx` the stored sign-ins (`auth.json`), the sessions, `permissions.json` and your config (`config.jsonc`, also when it is a link, and copies of it whose name starts with `config.json`), and on Linux the environment of processes (`/proc/<pid>/environ`). They are closed under every name that the system has for them, such as a symlink, `/System/Volumes/Data/...` on macOS or a bind mount, and the sign-ins and the config also as hard links. A hard link that you make to a session log, and a copy elsewhere, such as a backup, are not recognised. When cx cannot tell whether a path leads to one of these files, it refuses it too. A command can still read them: `cat` of one asks and then runs. Commands that run can read every file that you can read. `todo` keeps the model's task list, `question` asks you something, and `read_tool_result` reads the rest of a long tool output. What these tools return goes to the model provider.

When a tool needs your permission, cx shows what it would do: the diff, the whole command, or the address, and why it asks when that is not just the mode. `y` allows it once, `n` denies it, Esc stops the turn. `a` and `p` allow calls like this one in the session or in the project, where that is possible: cx first shows what it will remember, `y` confirms that, `n` or Esc goes back, and Ctrl-C stops the turn. When it does not fit on the screen, cx says how many lines are missing, and Ctrl-O prints them all, up to 20,000 lines.

`y`, `a`, `p` and `n` answer only when the prompt has been on the screen for 300 ms and you have typed nothing for one second, also the `y` that confirms `a` or `p`. One that comes too early goes into your draft, and cx tells you to wait a second and press it again. Any other letter goes into your draft too, and so does a paste, which never answers a prompt. Letters that follow a `y` within about 50 ms, in practice a paste, are text too and answer nothing. A `y` that you type by hand after a pause of a second answers, also when more letters follow (see the next paragraph). Enter does nothing for 300 ms after your answer, so that it does not send a draft that you have not finished.

Take care when you pause while you type a message. If a prompt is open and you go on after a second, the next letter counts, also in the middle of a word: if the next letter you type is `y`, it allows the call, and `n` denies it.

When the window shows too little of the call, `y`, `a` and `p` do not answer, and cx says `window too small`. Make the window larger, or press `n` or Esc.

Control characters, and characters that you could not see, are written out in what cx shows, for example `\x1b` or `\u{200b}`.

## Questions

The model can ask you something. Type the number of an answer, choose one with the arrow keys, or type your own answer. Enter sends it, and Esc stops the turn.

A question takes keys once it has been on the screen for 300 ms; a key that comes too early starts the 300 ms again. Letters that come too early go into your draft, which comes back after the question. The one-second rule does not apply here: if you pause briefly while you type a message, the rest of it goes into the answer, and Enter sends that to the model.

## Leaving

You can leave with `/quit`, Ctrl-D, Ctrl-C twice, by closing the window, or with a signal such as SIGTERM. `/quit` also works while a turn runs, and stops it, but not while a permission prompt or a question is open: press Esc first. A waiting message is not sent, and text that you have not sent is lost.

Leaving stops every command that runs, also the background jobs, and cx does not say so. This is true for each of these ways, also when you close the window or when a second signal ends cx at once. Only when cx crashes or is killed with `kill -9`, the commands can go on running.

A second SIGINT or SIGTERM ends cx at once. The session then has no result for a call that was running. A second SIGHUP does not do that, because closing a window often sends two.

## When a turn does not stop

Esc and Ctrl-C normally stop a turn at once. When it still runs after 1.5 seconds, cx says `still stopping · press Ctrl-C to quit`. Ctrl-C then quits without waiting for the turn. In every case, leaving takes at most about 2 seconds more. The session is kept, and `cx -r <id>` with the id that cx prints goes on with it.

When cx cannot save the session, for example because the disk is full, the turn stops with an error. The session then goes on from what was saved, and the model does not know the rest; cx says whether your message is part of that.

The tools for files refuse everything that is not a regular file, such as named pipes and devices, because reading one may never end. A config file that is not a regular file, such as a `cx.jsonc` that is a pipe, is an error when cx starts.

## Colours

`NO_COLOR=1` turns colours off.
