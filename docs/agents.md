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

Subagents run through the `task` tool, which comes in a later version; for now they are listed only.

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

## The title agent

In the UI, after the first turn of a new session ends, a small model of the same provider (or `compaction.model`) writes a title of a few words from your first message and the reply, each cut to 2 KiB. It replaces the title made from your first message. It gives up after 15 seconds or on Esc, and says nothing when it fails. Its tokens are in the session and in `/cost`. `"agent": {"title": {"disable": true}}` turns it off; `cx ask` never asks for a title.
