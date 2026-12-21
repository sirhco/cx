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
- An agent with a `model` brings it along when you choose it, unless you started cx with `--model`. The order for the first model is `--model`; the model of the agent that `--agent` chose; the session's model; the model of the session's agent or of `default_agent`; `model` in config; then `CX_MODEL`. So `cx -c --agent review` continues the session on `review`'s model, as `/agent review` would, and `cx -c` alone keeps the session's model.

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
| `worktree` | optional: `true` runs the child in a git worktree of its own (see [Worktrees](#worktrees)) |

The model gets one result per call:

```
task_id: <id>
agent: explore
status: done | cancelled | step limit | failed
error: <reason>          (only when failed)
worktree: <path>         (only for a worktree that stays; see Worktrees)

<the child's last message>
```

A call that cannot start fails with a message, and the turn goes on: an unknown agent or one the parent may not start names the agents it may start, a wrong `task_id` lists the valid ones, a 33rd task in one turn says to do the rest itself or in the next turn, and a second call with the same call id in one reply does not run.

### Children

Each task is a session of its own, under the parent's project, with `parent` and `agent` in its meta data. `/resume`, `cx -r` and `cx ask -r` refuse it (`session <id> is a task of session <parent>; resume that one`), and `-c` never picks it. A child has its own history, todos, read files, background shells (stopped when it ends) and step limit (its agent's `steps`, at most `max_steps`); on its last step it gets no tools, and if it still calls one its status is `step limit`. It shares the parent's permissions, hooks, MCP servers, skills and providers, and runs on its agent's `model` or else the parent's. Its requests are in its own session, and its cost is added to the parent's session too, so `/cost` counts it, also after a resume.

### Permissions of a child

A child is offered only the tools both agents allow, never `task`, and nothing that a rule without a pattern of either agent denies. Each call is judged with the parent's mode, your rules, the project's, your approvals, and the rules of both agents; the stricter answer wins. A child's question reaches you with its label first: `explore · Find auth code: Allow shell?`. Questions of several children come one at a time, in the order they asked. An approval you give a child for the session or the project also counts for the parent and for every other child: that is by design, and worth knowing before you approve broadly from a child. In `cx ask`, a child's question has nobody to answer it: the call is denied and `cx ask` exits 2; `--yes` approves for children as for the parent.

### Running together

The `task` calls that follow one another in a model step run together, at most 4 at once; the rest wait and start in the order the model wrote them. Their results come back in that order too. Other calls of the step run before or after the tasks, never at the same time: a call between two tasks waits for the first, and the second waits for it. Esc, Ctrl-C and SIGINT stop every child: running ones end `cancelled`, waiting ones never start, and each child's log ends with a cancelled turn.

### Worktrees

With `worktree: true`, cx makes a git worktree for the task before it starts: the folder `.worktrees/<name>` in the repository's main folder, on a new branch `cx/<name>` from the last commit of the folder cx runs in. The name comes from the description: lower case, `a-z`, `0-9` and `-`, at most 40 characters, `task` when nothing is left. When the folder or the branch is taken, cx tries `<name>-2` up to `<name>-50`. Unless git ignores `.worktrees` already, cx adds `/.worktrees/` to the repository's `info/exclude` (`.git/info/exclude`, never `.gitignore`), and leaves anything else in `.worktrees` alone. A `.worktrees` that is a link or a file is refused: `cx keeps its worktrees only in a real folder: .worktrees in the main folder is a link or a file`. When making the worktree fails or is cancelled partway, cx removes what it made, the branch too, and says what it could not remove; a cancel that interrupts this cleanup stops it, and then what is left is not listed. It never removes a worktree, folder or branch that was there before: a worktree that git still has registered at the folder (one whose folder was deleted, say) is refused with `git already has a worktree at <folder>; cx leaves it alone`, and a folder or branch that another program made while cx chose the name is left alone too. There is one narrow exception: when a git command of cx's is stopped by a cancel or its time limit at the very moment another program makes the same folder or branch, cx cannot tell the two apart and may remove the other program's. If cx itself is killed partway, `cx worktree remove --force <name>` removes a worktree it left, also one that git left locked; a branch `cx/<name>` left without a worktree goes with `git branch -D cx/<name>`.

The child works in the worktree: it is the child's project folder for its tools, its prompt, its hooks and its permissions. A file of your main folder is outside that project for the child, so reading or changing it asks as for any folder outside the project.

When the child ends, cx looks at the worktree. When the child changed no file and made no commit, cx removes the worktree and its branch. Otherwise the worktree stays, and the result says what is in it:

```
worktree: /path/to/repo/.worktrees/fix-auth
branch: cx/fix-auth
commits: 1
changed files:
  M src/auth.zig
  ?? src/auth_test.zig
```

At most 50 files are listed, then `… N more`. When your folder had changes that were not committed, a warning comes before these lines, also when the worktree was removed: `warning: the task started from the last commit; the uncommitted changes of <folder> are not in its worktree`. When cx cannot remove an empty worktree, the result has the line `worktree: <path> (not removed: <why>)` in their place; for a task cancelled while cx removed it, `<why>` is `the task was cancelled`.

A `task_id` call goes on in the task's worktree, with or without `worktree`. When that worktree was removed, the call fails: `the worktree of task <id> was removed; start a new task`. It fails the same way when a later worktree took the same name: cx gives each worktree an identity of its own and records it with the task.

Before every git command cx runs the same check as auto mode's for git: a repository whose config could start a program (hooks, filters, `core.sshCommand`, `core.fsmonitor` and other keys) or that cx cannot read is refused: `cx does not run git in this repository: its settings or files could make git start other programs`. Git runs with hooks off, without prompts, without fetching, with a `PATH` that leaves out the project, and with at most 30 s and 1 MiB of output per command. `worktree: true` outside a git repository fails with `worktree: true needs a git repository`; in a repository without a commit, with `the repository has no commit yet; a worktree needs one`.

### Limits

4 children at once, 32 tasks per turn, a 64 KiB prompt, a 100-byte description, 20 earlier ids listed in a `task_id` error, 20 child lines per card in the UI, 50 changed files in a result, worktree names of 40 characters and 50 tries, and 30 s and 1 MiB of output per git command.

### What to keep in mind

- An approval given in a child counts for the parent (see above).
- A project agent's description is in the `task` tool's description, and its prompt steers the child, even though cx frames it as data; its `model` may choose a costlier configured model. `cx agent list` shows where each agent comes from and its model.
- The model writes each child's prompt. A child knows only that prompt, not your conversation.
- Your own global git config (for example a Git LFS filter) still runs in worktree commands, as in your own shell. The safety check refuses many real repositories, for config keys it does not know; worktrees are then unavailable there, with its message.
- An approval you give a worktree child for "every edit in the project" also counts for the parent, in your main folder.
- Kept worktrees take disk space until you run `cx worktree remove`.

## `cx worktree`

```
cx worktree list
cx worktree create [name]
cx worktree remove <name> [--force]
```

`list` shows cx's worktrees of the repository you are in (also from inside one of them): its name, branch, folder and state, `changes`, `clean` or `missing` (the folder is gone). Worktrees that cx did not make, and any other folder in `.worktrees`, are not listed. `create` makes one as a task would (`task` when no name is given) and prints its folder. `remove` removes a worktree and its branch; with changed files or new commits it refuses unless you pass `--force`. A worktree that git left locked (by a cx that was killed while making it, say) is removed only with `--force`. For a `missing` worktree cx deletes only that worktree's entry in the git folder, never running a whole-repository `git worktree prune`; when it cannot find that entry it says so, and `git worktree prune` and then `git branch -D cx/<name>` remove what is left. Outside a git repository each prints `cx: not in a git repository`. Kept worktrees stay until you remove them.

## The title agent

In the UI, after the first turn of a new session ends, a small model of the same provider (or `compaction.model`) writes a title of a few words from your first message and the reply, each cut to 2 KiB. It replaces the title made from your first message. It gives up after 15 seconds or on Esc, and says nothing when it fails. Its tokens are in the session and in `/cost`. `"agent": {"title": {"disable": true}}` turns it off; `cx ask` never asks for a title.
