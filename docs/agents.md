# Agents

An agent is a way of working: which tools the model is offered, which rules hold on top of yours, what it is told, and how many steps a turn may take. Every turn runs under one primary agent. The footer shows it next to the model: `anthropic/claude-sonnet-5-5 · plan · ask`.

## The built-in agents

| Agent | Mode | Tools | Rules | Notes |
|---|---|---|---|---|
| `build` | primary | every tool | none | the default |
| `plan` | primary | `read`, `glob`, `grep`, `skill`, `todo`, `question`, `read_tool_result`, `web_fetch`, `web_search`, `task(explore)` | deny `edit`, `shell`, `mcp` | plans and changes no file |
| `explore` | subagent | `read`, `glob`, `grep`, `read_tool_result` | deny `edit`, `shell`, `mcp` | 100 steps; fast search of the code |
| `general` | subagent | every tool but `task` | none | research and changes in several steps |
| `title` | internal, hidden | none | none | names a new session in the UI |
| `compaction` | internal, hidden | none | none | writes compaction summaries; cannot be changed |

Subagents run through the `task` tool: see [Tasks](#tasks).

## Choosing the agent

- `cx --agent plan` and `cx ask --agent plan` choose it for the session.
- `/agent` in the UI lists the primary agents; `/agent plan` chooses one. Not while a turn runs: cx says so and keeps the line in the composer.
- Without a choice: the agent of the session you continue (`-c`, `-r`, `/resume`), then `default_agent` from your config, then `build`.
- An agent that cannot be the primary one (a subagent, `title`, `compaction`, or a name nobody defined) is refused: `cx ask` exits 1 before a session starts; the UI says so in red and keeps the agent it had, or, for `cx --agent`, starts with the next one in this order. A `default_agent` or a session's agent that is gone falls back to `build` with a line that says so.
- An agent with a `model` brings it along when you choose it, unless you started cx with `--model`. The order for the first model is `--model`, the session's model, the agent's, `model` in config, then `CX_MODEL`.

## Your own agents

In `~/.cx/config.jsonc` (or `CX_CONFIG_CONTENT`):

```jsonc
{
  "default_agent": "review",
  "agent": {
    "review": {
      "description": "Reviews changes and reports problems",
      "mode": "primary",
      "model": "anthropic/claude-sonnet-5-5",
      "prompt": "Review the diff. Change nothing.",
      "tools": ["read", "glob", "grep", "shell"],
      "permissions": [{ "tool": "shell", "pattern": "git *", "action": "ask" }],
      "steps": 30
    },
    "plan": { "steps": 20 },
    "title": { "disable": true }
  }
}
```

Or as a file: `~/.cx/agents/<name>.md` (yours) or, in the project, `.cx/agents/<name>.md` and `.claude/agents/<name>.md`. The file name is the agent's name, unless the front matter has `name`; the front matter has the fields and the body is the prompt:

```markdown
---
description: Reviews changes and reports problems
mode: primary
tools: read, glob, grep, Bash
permissions: [{"tool": "shell", "pattern": "git *", "action": "ask"}]
steps: 30
---
Review the diff. Change nothing.
```

### Fields

| Field | What it is |
|---|---|
| `description` | one line, up to 1,024 characters; a new agent needs one |
| `mode` | `primary`, `subagent` (default) or `all` |
| `model` | `provider/model`; absent or `inherit`: the conversation's model. A model cx does not know is dropped with a note |
| `prompt` | up to 64 KiB, added after cx's system prompt (a file's body) |
| `tools` | the tools it is offered, up to 256 entries; absent: every tool. Globs (`mcp__github__*`), `task(explore, general)`, and Claude Code's names (`Read`, `Bash`, `Edit`, …) work; a Claude Code name without a cx tool (`NotebookEdit`, …) is dropped with a note, any other unknown name skips the agent. As a list, a comma-separated line, or YAML `- item` lines |
| `permissions` | up to 500 rules in the format of [Permissions](permissions.md#rules), "ask" and "deny" only; in a file, a JSON array on one line |
| `steps` | 1 to 10,000; a turn takes at most this many steps, and never more than `max_steps` |
| `hidden` | `true` leaves it out of `/agent`'s list; it can still be chosen by name |

Names are 1 to 32 characters of `a-z`, `0-9` and `-`, not starting with `-`.

### Which definition wins

Your own definitions override, field by field, and later wins: the built-ins, then your config's `agent`, then `~/.cx/agents`. `tools` and `permissions` replace the whole list; a non-empty body replaces the prompt. The project's files, `.cx/agents` and then `.claude/agents`, only add agents with new names and never replace one: a project file named `plan`, or a `.claude/agents` file with a name `.cx/agents` already has, is skipped with a note. A project config's `agent` and `default_agent` are ignored with a warning. Project agents need no trust answer: they can only narrow what runs, and their prompts are framed as data from the repository.

In your config, `title` takes only `disable`, and `compaction` takes nothing; anything else set for them is ignored with a note. `disable` is not a front matter key, so an agent file cannot turn the title agent off.

At most 200 agent files and 200 config entries are read; a file over 64 KiB is skipped. A project file that links outside the project is skipped.

### What cx says about them

A definition cx cannot use is skipped with one line, such as `agent bad in ~/.cx/agents/bad.md skipped: mode must be primary, subagent or all`. The UI shows these lines dim when it starts and `cx ask` prints them as warnings, at most 10, then how many more there are.

## `cx agent list`

With `{"agent": {"plan": {"steps": 20}}}` in `~/.cx/config.jsonc`, and `foo.md` and `plan.md` in the project's `.cx/agents`:

```text
build       primary          built-in                                 Builds and changes things with every tool (the default)
plan        primary          ~/.cx/config.jsonc (overrides built-in)  Plans the work: reads and searches, changes no file
explore     subagent         built-in                                 Searches the codebase fast and reports paths and line number
general     subagent         built-in                                 Researches and makes changes in several steps on its own
title       internal hidden  built-in                                 Writes a session's title after its first turn
compaction  internal hidden  built-in                                 Summarizes a conversation when it is compacted
foo         subagent         .cx/agents/foo.md                        Finds foo
skipped .cx/agents/plan.md: agent plan: a project agent cannot replace one that exists
```

One line per agent: name, mode, where it comes from, and the first 60 characters of its description; then the skipped definitions and the notes. It reads only config and agent files and exits 0; a broken config exits 1.

## Tools and rules under an agent

The model is offered only the agent's tools. A call of another tool fails with `tool 'write' is not available to agent plan`, without hooks or a question. With many MCP tools behind `toolbox`, `toolbox` is offered when the agent allows one of them, and it finds and calls only those.

An agent's rules hold on top of yours and the project's, in every mode: the stricter answer wins. They can deny or ask, never allow, and an approval you gave does not get past them. An agent's "ask" asks even in `full-access`; without a terminal, `cx ask --yes` runs it. See [Permissions](permissions.md#rules-of-an-agent).

## Tasks

A primary agent that may start a subagent is offered the `task` tool. Its description lists the agents it can start (mode `subagent` or `all`, not hidden), fixed when the conversation's first turn starts. A call has:

| Argument | What it is |
|---|---|
| `description` | 1 to 100 bytes after trimming; the child session's title and the card's |
| `prompt` | the whole task, up to 64 KiB; the child sees nothing else of the conversation |
| `agent` | the agent that runs it; the parent agent's `tools` decide which it may start (`task(explore)`) |
| `task_id` | optional: an earlier task of the same agent in this session, to go on with it |
| `worktree` | `true` is refused for now: `worktrees are not supported yet` |

The model gets one result per call:

```
task_id: <id>
agent: explore
status: done | cancelled | step limit | failed
error: <reason>          (only when failed)

<the child's last message>
```

A call that cannot start fails with a message, and the turn goes on: an unknown agent or one the parent may not start names the agents it may start, a wrong `task_id` lists the valid ones, a 33rd task in one turn says to do the rest itself or in the next turn, and a second call with the same call id in one reply does not run.

### Children

Each task is a session of its own, under the parent's project, with `parent` and `agent` in its meta data. `/resume`, `cx -r` and `cx ask -r` refuse it (`session <id> is a task of session <parent>; resume that one`), and `-c` never picks it. A child has its own history, todos, read files, background shells (stopped when it ends) and step limit (its agent's `steps`, at most `max_steps`); on its last step it gets no tools, and if it still calls one its status is `step limit`. It shares the parent's permissions, hooks, MCP servers, skills and providers, and runs on its agent's `model` or else the parent's. Its requests are in its own session, and its cost is added to the parent's session too, so `/cost` counts it, also after a resume.

### Permissions of a child

A child is offered only the tools both agents allow, never `task`, and nothing that a rule without a pattern of either agent denies. Each call is judged with the parent's mode, your rules, the project's, your approvals, and the rules of both agents; the stricter answer wins. A child's question reaches you with its label first: `explore · Find auth code: Allow shell?`. Questions of several children come one at a time, in the order they asked. An approval you give a child for the session or the project also counts for the parent and for every other child: that is by design, and worth knowing before you approve broadly from a child. In `cx ask`, a child's question has nobody to answer it: the call is denied and `cx ask` exits 2; `--yes` approves for children as for the parent.

### Running together

The `task` calls that follow one another in a model step run together, at most 4 at once; the rest wait and start in the order the model wrote them. Their results come back in that order too. Other calls of the step run before or after the tasks, never at the same time: a call between two tasks waits for the first, and the second waits for it. Esc, Ctrl-C and SIGINT stop every child: running ones end `cancelled`, waiting ones never start, and each child's log ends with a cancelled turn.

### Limits

4 children at once, 32 tasks per turn, a 64 KiB prompt, a 100-byte description, 20 earlier ids listed in a `task_id` error, and 20 child lines per card in the UI.

### What to keep in mind

- An approval given in a child counts for the parent (see above).
- A project agent's description is in the `task` tool's description, and its prompt steers the child, even though cx frames it as data; its `model` may choose a costlier configured model. `cx agent list` shows where each agent comes from and its model.
- The model writes each child's prompt. A child knows only that prompt, not your conversation.

## The title agent

In the UI, after the first turn of a new session ends, a small model of the same provider (or `compaction.model`) writes a title of a few words from your first message and the reply, each cut to 2 KiB. It replaces the title made from your first message. It gives up after 15 seconds or on Esc, and says nothing when it fails. Its tokens are in the session and in `/cost`. `"agent": {"title": {"disable": true}}` turns it off; `cx ask` never asks for a title.
