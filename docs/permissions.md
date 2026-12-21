# Permissions

Before a tool runs, cx decides: run it, ask you, or refuse it. The mode says what runs without a question. Rules in your config, and approvals that you give in a prompt, change that for single commands, files and sites.

cx has no sandbox. A command that runs can do everything that you can do.

## Modes

| | `ask` | `accept-edits` | `auto` | `full-access` |
|---|---|---|---|---|
| Read and search files in the project | runs | runs | runs | runs |
| Edit files in the project | asks | runs | runs | runs |
| Commands that only read | asks | asks | runs | runs |
| Other commands, web pages | asks | asks | asks | runs |
| Read or edit outside the project | asks | asks | asks | runs |

Secret files, cx's own files, and edits of `.git`, `.cx` and `cx.jsonc` are exceptions to the table: see below.

`ask` is the mode at the start, unless you choose another one:

- `cx --mode auto` or `cx ask --mode auto`, for this run;
- `"permission_mode": "auto"` in `~/.cx/config.jsonc`, for every run;
- `/mode` in the UI, or Shift-Tab for the next one. Shift-Tab never leads to `full-access`, and `/mode` asks once more before it.

The footer shows the mode. A change also counts for the rest of a running turn, but not for a question that is already open. `/clear` and `/resume` keep the mode.

If your project is your home folder, a folder above it, or `/`, every edit counts as outside the project.

## What asks in every mode

These ask in every mode but `full-access`, whatever you have approved or allowed before. `cx ask --yes` does not run them.

- **Secret files:** `.env` and `.env.*` (but not `.env.example`, `.env.sample` and `.env.template`), `*.pem`, `*.key`, `id_rsa*`, `id_ecdsa*` and `id_ed25519*` (but not `*.pub`), `.netrc`, `.git-credentials`, `.pypirc`, `~/.npmrc`, and everything in `~/.ssh`, `~/.aws`, `~/.gnupg`, `~/.kube`, `~/.docker`, `~/.config/gcloud` and `~/.config/gh`.
  - This counts for the tools that read and edit files, and for commands that have the file's name written out (`cat .env`).
  - A glob that starts with `.env` counts too: `cat .env*`, `cat .env?` and `cat .env[.]local`, also `cat .env.example*`. Any other name that the shell makes does not: `cat .e?v` and `grep -rn SECRET .` print `.env`, even with `--yes`. Only cx's own `grep` tool leaves secret files out of a search, and says so; the command `grep` does not. `glob` lists their names.
  - A word that is only a search pattern is no file: `grep event.key a.c` is fine.
  - A project's instruction files (`AGENTS.md`, and what `instructions` in its `cx.jsonc` names) go to the model without a question. In every mode, cx leaves out one that is a secret file, one of cx's own sign-ins, sessions or config, or a symlink to such a file, and says so once. It also leaves out a file when it cannot tell whether that is one of its own, and one that a "deny" rule for `read` covers. It does not recognise a hard link to a secret file or to a session. Files that `instructions` in your own `~/.cx/config.jsonc` names are always sent.
- **Dangerous commands:** `rm` with both a recursive and a force option; `sudo`, `doas`, `su`; a `git push` that overwrites or deletes (`--force`, `-f`, `--delete`, `+branch`, `:branch`); `git clean` with `-f` (also with `-n` beside it) or with `-c clean.requireForce=false`; `find` with `-delete`; a shell that reads a pipe, such as `curl … | sh`; `mkfs`; `dd` to a device (but not `/dev/null`); `chmod` with `777`, `a+w` or `o+w`. cx also looks inside `$(…)`, `bash -c '…'`, `env`, `xargs`, `time`, `nohup`, `find -exec` and the like.

This is there for accidents, not for attacks. A script, or another program, can do the same things without cx noticing, and cx does not look at git's config files: where `clean.requireForce` is off there, a plain `git clean` deletes and is not on the list.

**Edits of `.git`, `.cx` and `cx.jsonc`**, in any folder, ask in every mode but `full-access`, also when you approved edits: they change what git and cx do. This holds for the tools that edit files only:

- an `allow` rule for `edit` that names the path lifts it, and `--yes` runs it;
- commands are not looked at: `touch .git/hooks/x` or `cp a .cx/z` run when a rule such as `allow shell touch *` or an approval of `touch …` covers them.

cx's own sign-ins, sessions and config are closed to the file tools in every mode, without a question: see [the UI guide](ui.md#permission-prompts). This is about the file tools. A command such as `cat ~/.cx/auth.json` is not refused; it asks, and runs in `full-access`.

## Commands that only read

In `auto`, these run without a question, with their usual options, and only on files in the project: `ls`, `pwd`, `cat`, `head`, `tail`, `wc`, `file`, `stat`, `which`, `echo`, `uname`, `basename`, `dirname`, `true`, `grep`, and `git` with `status`, `diff`, `show`, `log`, `rev-parse` or `branch` (`git branch` only to list).

They may be joined with `|`, `&&` and `;`. A line with anything else in it asks: variables, `*`, redirections to a file, `cd`, `grep -r`, `tail -f`, `git -C`. cx asks too when it is not sure: with fish as your shell, or when the program that would run is inside the project.

`git` can start other programs through its settings, so before it runs cx looks at the repository, and asks when it finds settings it does not know, submodules, partial or sparse clones, or other unusual things (see Limits). git then runs without the hooks and helper programs of the project.

Builds and tests ask in `auto`, because they run code that the model may just have written. You can approve them once for the project.

## Approving more than one call

The prompt offers up to four keys:

| Key | What it does |
|---|---|
| `y` | allows this call |
| `a` | allows calls like this one in this session |
| `p` | allows calls like this one in this project, also later |
| `n` | refuses |

Esc stops the turn. After `a` or `p`, cx first shows exactly what it will remember. `y` remembers it and runs the call. `n` and Esc go back, and Ctrl-C stops the turn. If you stop the turn while cx is storing an approval, nothing is stored.

All these keys count only when the prompt has been on the screen for 300 ms and you have typed nothing for a second, also the `y` of the second step. Letters that follow a `y` within about 50 ms, in practice a paste, are text and answer nothing. A `y` that you type by hand after a pause of a second answers, also in the middle of a word: take care when you pause while you type a message. See [the UI guide](ui.md#permission-prompts).

| For | cx remembers |
|---|---|
| an edit in the project | all edits in the project (`a` only) |
| a file outside the project | its folder with everything in it, for reading or for editing |
| a web page | the site, such as `docs.example.com` |
| a well-known command | its beginning, shown as `zig build test …`: any words may follow |
| any other command | exactly these words |

- Well-known commands are the usual subcommands of `git`, `npm`, `cargo`, `go`, `zig` and similar tools, test runners and formatters, and a few plain commands such as `ls`, `cat`, `mkdir` or `touch`.
- A remembered beginning also covers arguments that you have not seen. For `cat`, `ls`, `touch` and the like it covers only files in the project, but it does not look at `.git`, `.cx` or `cx.jsonc`: after `a` for `touch made`, `touch .git/hooks/x` runs without a question.
- `a` and `p` are missing when one approval cannot describe the call:
  - a line with several commands, `$`, `*`, redirections and the like;
  - `cat`, `ls`, `touch` and the like with a file outside the project (`cat /etc/hosts`);
  - anything that always asks, and a folder that is `/`, your home folder or above it.
- For other commands they are offered with files outside the project too (`cp /etc/hosts here`, `python3 /etc/x.py`, `zig build --prefix /nope`), and what is remembered then covers outside paths: `zig build …` also runs `zig build --prefix /other`.
- For a site, cx remembers the host in lower case, with its port when that is not the usual one.

Where approvals are kept:

- `/clear`, `/resume` and leaving end the approvals of a session.
- Those of a project are in `~/.cx/permissions.json`, at most 1,000 per project, under the project's folder: if another project later takes the same folder, it gets them too.
- Commands are stored as plain text, also a token that you typed into one.
- A `permissions.json` that is a link is replaced by a file, and a broken one is not used and not overwritten.
- When cx cannot store an approval (another cx holds the file for more than a second, or the file is broken), the call still runs and cx says that it was not remembered.

`/permissions` shows the mode, the approvals and the rules, with long commands cut in the middle, and lets you remove an approval (the first row, "keep all", changes nothing). A removed approval stops counting at once. Another cx that is running keeps it until it restarts or changes its own project approvals. When the file cannot be changed, the approval is gone only until this cx ends, and cx says so.

## Rules

In `~/.cx/config.jsonc`:

```jsonc
{
  "permission_mode": "auto",
  "permissions": [
    { "tool": "shell", "pattern": "zig build *", "action": "allow" },
    { "tool": "shell", "pattern": "git push *", "action": "ask" },
    { "tool": "edit", "pattern": "migrations/**", "action": "deny" },
    { "tool": "read", "pattern": "~/notes/**", "action": "allow" },
    { "tool": "web", "pattern": "*.ziglang.org", "action": "allow" }
  ]
}
```

| `tool` | `pattern` |
|---|---|
| `read`, `edit` | a path as in `.gitignore`, without `!`. Only a pattern that starts with `/` or `~/` matches outside the project. |
| `shell` | the words of a command. `*` as the last word stands for any further words; `touch` alone does not cover `touch a`. |
| `web` | a site, or `*.` and a domain for the domain and everything below it. |
| `mcp` | a glob over an MCP tool's offered name (`*` any characters, `?` one, brackets), such as `mcp__github__*`. |
| `*` | none: all tools |

Without a `pattern`, a rule covers everything of its tool. A file may have 500 rules.

- "deny" always wins where it matches, in every mode, with `--yes` and in `full-access`. What a rule can see is limited, see below.
- Of the other rules, the last one that matches decides. An approval that you gave in a prompt comes after your rules.
- "ask" and "deny" match when any part of a command line matches. "allow" matches only a line that is one simple command, so `allow touch *` does not cover `touch a && echo b`.
- "allow" does not lift what always asks, except the edit tools' ask for `.git`, `.cx` and `cx.jsonc` when the pattern names them without `*`: `allow edit src` does not cover `src/.git`.
- A site without a port covers every port in "deny" and "ask", and only the usual port of the scheme in "allow": `deny example.com` stops `example.com:8080` too, `allow example.com` does not cover it. A site with a port covers only that port. cx may follow a redirect from `http` to `https`, so it asks about `http://example.com` when there is a "deny" for `example.com:443`.
- A site pattern is compared with the address as cx reads it: case, a trailing dot and `%61` escapes do not matter, but `127.1`, `2130706433` and `bücher.de` (against `xn--bcher-kva.de`) are other sites. A "deny" for one spelling misses the others.
- A "deny" or "ask" rule for `read` also counts for the commands `ls`, `cat`, `head`, `tail`, `wc`, `file`, `stat` and `grep` when they name a file: `deny read .env` stops `cat .env` in every mode. Globs (`cat gen/*`), `cd gen && cat b.txt` and input redirections of any command (`sed p < gen/b.txt`) are looked at too, and when cx cannot tell whether a rule covers a file, it asks. A rule does not see:
  - `git`: with `deny read gen/`, `git diff gen/b.txt` and `git log -p gen/b.txt` show the file, and `git show HEAD:.env` prints `.env` in `full-access`;
  - what `grep -r` or `ls -R` find below a folder, and other programs such as `sed`, `cp`, `diff` or `python`;
  - `cat $x` and `echo a | xargs cat`;
  - commands at all, for `edit` rules: `deny edit migrations/**` does not stop `touch migrations/a`.
- When cx cannot read a command line and a "deny" rule could cover it, it asks, in every mode, and `--yes` does not answer.
- Words before a subcommand are skipped only for `git`: `deny shell git push *` stops `git -C d push`, but `deny shell npm test` does not stop `npm --prefix d test`. A `*` glued to the last word (`git push*`) is that character only; cx warns.
- On macOS `/tmp` is `/private/tmp`, and the same holds for any symlink. A "deny" or "ask" rule whose pattern starts with `/` also matches the real spelling of its folder: when cx starts, it resolves the part of the pattern before the first glob character (or, for parts that do not exist yet, the nearest folder above them that does). So `{ "tool": "read", "pattern": "/tmp/data/**", "action": "deny" }` stops `/private/tmp/data/x` too, and a deny of `/tmp/out.txt` covers `/private/tmp/out.txt` before the file exists. An "allow" rule gets no second spelling: it matches only as written, and both the given and the real path have to fit it. A symlink in a repository must never widen what you allow: with an allow of `/home/u/work/proj/out/**` and a committed `out -> /home/u/bin`, edits in `/home/u/bin` are not allowed by that rule. So on macOS an allow of `/tmp/data/**` does not cover `/tmp/data/x`, whose real path is `/private/tmp/data/x`; an allow that fits both spellings, as `/**/tmp/data/**` does, also allows `/var/tmp/data/` and every other `.../tmp/data/`. A pattern that has a glob in its first part (`/*/data`) has only the spelling it was written with.

### MCP tools

An MCP call asks in `ask`, `accept-edits` and `auto`, and runs in `full-access`, as a command that cx knows nothing about does. `{ "tool": "mcp", "pattern": "mcp__github__*", "action": "allow" }` allows every tool of the server `github` (and no tool of `githubx`); without a pattern a rule covers every MCP tool. A rule of tool `*` covers MCP calls only without a pattern, or with the pattern `*` as "ask" or "deny": `{ "tool": "*", "pattern": "*", "action": "allow" }` does not allow them. `a` and `p` in the prompt allow that one tool; a project approval is stored in `~/.cx/permissions.json` as `{"tool": "<name>"}`, and `/permissions` lists and removes it. A cx older than this one reads a file with such an entry as broken. A `toolbox` call is decided as the tool it names; a `toolbox` search runs without a question. See [MCP servers](mcp.md).

### Rules of an agent

An agent (see [Agents](agents.md)) may have "ask" and "deny" rules, in the same format. They hold in every mode, on top of yours and the project's, and the stricter answer wins: an agent's deny beats your allow and an approval you gave; an agent's ask asks even in `full-access` and offers no approval. A denied call says `permission denied by the rules of agent plan (deny edit: everything): this call did not run`. Without a terminal, `cx ask` stops at an agent's ask with exit 2, and `--yes` runs it. An agent's read rules also leave files out of `glob` and `grep`, as yours do.

### Children of a task

A child started by the `task` tool is judged with everything the parent is (your mode, rules, approvals, the project's rules) plus the rules of both the parent's agent and its own; the stricter answer wins. It is offered only the tools both agents allow, and none that a rule without a pattern of either agent denies. Its questions carry its label (`explore · Find auth code: Allow shell?`). An approval you give it counts for the parent too. In `cx ask`, its question denies the call and `cx ask` exits 2, unless `--yes`. A child with `worktree: true` has its worktree as its project: patterns and "inside the project" count from the worktree, and your main folder is outside it. See [Agents](agents.md#tasks).

### Rules of a project

`cx.jsonc` and `.cx/config.jsonc` may have "ask" and "deny" rules, and they hold in every mode, within what a rule can see (see above). "allow" and `permission_mode` are ignored there, with a warning: a project that you have just cloned must not decide what runs. When cx does not understand a project's rule, it asks before every call that the rule could deny.

Patterns count from the root of the project, also in a `cx.jsonc` in a subfolder: a rule for `gen/x` in `sub/cx.jsonc` is about `gen/x` in the root, not about `sub/gen/x`. To cover that one, write `sub/gen/x`.

## Without a terminal

`cx ask` cannot ask, so it refuses what would ask, and ends with exit code 2. That includes reading outside the project. A call that a "deny" rule refuses does not change the exit code.

- `--mode` chooses another mode.
- `--yes` runs what would ask, but not what always asks (a secret file that is named, a dangerous command) and not a command that a "deny" rule might cover.
- `--mode full-access` runs everything except what a "deny" rule covers or might cover, and what a rule asks for; with `--yes`, the last is run too. The file tools still refuse cx's own files.
- The file tools never open cx's own sign-ins, sessions and config, in any mode.

## Commands have no terminal

The commands that the model runs, with the `shell` tool and as background jobs, start in a session of their own, with no terminal. They cannot read what you type or write to your screen: a program that opens `/dev/tty` gets an error at once ("Device not configured" on macOS, "No such device or address" on Linux) instead of waiting for input that would never come. So `sudo` without `-S` or `-A`, an `ssh` password or passphrase prompt, a `git` credential prompt and editors such as `vim` fail fast.

To do such a thing:

- run the command yourself, in another terminal;
- load your keys into `ssh-agent`;
- use `sudo -A` with an askpass program;
- set up a git credential helper.

Hooks and workflow checks are your own commands, not the model's: they keep cx's terminal as before.

## Web pages

When a page sends cx to another site, or from `https` to `http`, cx does not follow. The model gets the new address and has to ask for it.

cx refuses `https` through a proxy (`HTTPS_PROXY` or `ALL_PROXY`, also in lower case), and says so, because the standard library of this Zig version would send the request without encryption. Unset the variable for cx, or put the host in `NO_PROXY`. Earlier versions of cx did send such requests unencrypted: if you used cx with a proxy for `https`, replace your API keys and sign in again. With a `socks5://` address cx connects directly.

## Limits

- `git` asks in `auto` also for: a repository that shares objects (`--shared`, `--reference`), the `reftable` format, `git lfs install --local`, and an index written with `index.threads` or `index.recordEndOfIndexEntries`. It runs with the log format `medium` and without the project's folders in `PATH`, so a `git-lfs` that is only in `node_modules` is not found.
- A program that your own git settings name by a relative path (`diff.external`, `diff.*.textconv`, `filter.*`) can be the project's, and runs.
- Other linked worktrees of a repository, and a link made with `npm link`, are not looked for in `PATH`.
- `git diff`, `git show` and `git log -p` print a tracked secret file, such as a changed `.env`, without a question when they do not name it.
- Your own start-up files, such as `~/.zshenv`, can change `PATH` after cx has looked at it.
- A "deny" rule for `web` stops cx's own `web_fetch`, not a command: `curl` of the same site asks, or runs where commands run. A "deny" rule for `shell`, such as `curl *`, stops `curl`, but no other program.
- cx does not know which files an arbitrary command touches. A "deny" rule for `read` does not stop the cases listed under Rules; a "deny" rule for `shell` can, for each command you name, such as `git diff *`.
