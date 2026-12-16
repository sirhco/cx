# Skills

A skill is a folder with a `SKILL.md`: instructions for one kind of task, and files they use. cx tells the model the name and description of each skill; when a task fits, the model loads the instructions with the `skill` tool. You can send one yourself with `/<name>`.

## Where they go

`<folder>/<name>/SKILL.md`, in this order:

1. `~/.cx/skills` (yours)
2. `.cx/skills` in the project root
3. `.claude/skills` in the project root
4. `.agents/skills` in the project root

When two skills have the same name, the first in this order wins; `/skills` lists the other as shadowed. A `SKILL.md` or skill folder in the project that is a link to outside the project is skipped; yours may link anywhere.

## SKILL.md

```markdown
---
name: deploy
description: Deploys the app to staging. Use when the user asks to deploy or ship.
---
Run `task deploy:staging`, then check https://staging.example.com/health.
```

The front matter is a `---` block at the top. `name` (`a-z`, `0-9` and `-`, 1 to 64 characters; it need not equal the folder's name) and `description` (1 to 1,024 characters) are required; other keys are ignored. Values may be plain, quoted, or `>` and `|` blocks. A skill without a valid `name` and `description` is skipped, and `/skills` says why.

## Using skills

- The system prompt lists `name: description` of each skill, as data, not instructions (a project's skills come from the repository), at most 16 KiB; past that, the rest are left out of the list with one line that says how many, and still work by name. No skill's instructions are in the system prompt.
- The `skill` tool takes `{"name": "<name>"}`, reads `SKILL.md` fresh, and returns `skill folder: <path>` and the instructions without the front matter. It is offered only when at least one skill exists. An unknown name lists the skills there are.
- `/<name> [text]` in the UI sends the instructions, then your text, as one message. The transcript, the Up key and a resumed session show what you typed. `/` completion offers skills with their descriptions. A command of cx's own with the same name wins, and `/skills` says so. `//name` sends a message that starts with `/`.
- `/skills` lists each skill with its name, folder and description, then the shadowed and skipped ones with the reason.
- `read`, `glob` and `grep` inside a skill's folder run without asking, in every mode, unless a "deny" rule, a secret file or an unverified target says otherwise. Writes there and `shell` follow the usual rules.

Skills are found when a session is opened (after cx has drawn its first screen), at `/clear` and `/resume`, and once per `cx ask` run. A changed `SKILL.md` body counts at once; a new skill, or a new name or description, from the next of these.

## Limits

| What | Limit |
|---|---|
| Folders read in one skills folder | 256, in byte order of their names |
| Skills | 200, in the order above; the rest are skipped with one note |
| `SKILL.md` | 256 KiB |
| The list in the system prompt | 16 KiB |
