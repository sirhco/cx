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

`ask` is the mode at the start, unless you choose another one:

- `cx --mode auto` or `cx ask --mode auto`, for this run;
- `"permission_mode": "auto"` in `~/.cx/config.jsonc`, for every run;
- `/mode` in the UI, or Shift-Tab for the next one. Shift-Tab never leads to `full-access`, and `/mode` asks once more before it.

The footer shows the mode. A change also counts for the rest of a running turn, but not for a question that is already open. `/clear` and `/resume` keep the mode.

If your project is your home folder, a folder above it, or `/`, every edit counts as outside the project.

## What asks in every mode

These ask in every mode but `full-access`, whatever you have approved or allowed before. `cx ask --yes` runs none of the first two, but it does run the edits of the third.

- **Secret files:** `.env` and `.env.*` (but not `.env.example`, `.env.sample` and `.env.template`), `*.pem`, `*.key`, `id_rsa*`, `id_ecdsa*` and `id_ed25519*` (but not `*.pub`), `.netrc`, `.git-credentials`, `.pypirc`, `~/.npmrc`, and everything in `~/.ssh`, `~/.aws`, `~/.gnupg`, `~/.kube`, `~/.docker`, `~/.config/gcloud` and `~/.config/gh`. This counts for the tools that read and edit files, and for commands that name such a file. A word that is only a search pattern is no file: `grep event.key a.c` is fine. `grep` leaves secret files out of a search and says so, and `glob` lists their names.
- **Dangerous commands:** `rm` with both a recursive and a force option; `sudo`, `doas`, `su`; a `git push` that overwrites or deletes (`--force`, `-f`, `--delete`, `+branch`, `:branch`); a shell that reads a pipe, such as `curl … | sh`; `mkfs`; `dd` to a device (but not `/dev/null`); `chmod` with `777`, `a+w` or `o+w`. cx also looks inside `$(…)`, `bash -c '…'`, `env`, `xargs`, `time`, `nohup`, `find -exec` and the like.
- **Edits of `.git`, `.cx` and `cx.jsonc`**, in any folder, also with an approval for edits: they change what git and cx do.

This is there for accidents, not for attacks. A script, or another program, can do the same things without cx noticing, and `find -delete` is not on the list.

cx's own sign-ins, sessions and config are closed to the file tools in every mode, without a question: see [the UI guide](ui.md#permission-prompts). A command such as `cat ~/.cx/auth.json` is not refused; it asks, and runs in `full-access`.

## Commands that only read

In `auto`, these run without a question, with their usual options, and only on files in the project: `ls`, `pwd`, `cat`, `head`, `tail`, `wc`, `file`, `stat`, `which`, `echo`, `uname`, `basename`, `dirname`, `true`, `grep`, and `git` with `status`, `diff`, `show`, `log`, `rev-parse` or `branch` (`git branch` only to list).

They may be joined with `|`, `&&` and `;`. A line with anything else in it asks: variables, `*`, redirections to a file, `cd`, `grep -r`, `tail -f`, `git -C`. cx asks too when it is not sure: with fish as your shell, or when the program that would run is inside the project.

`git` can start other programs through its settings. Before it runs, cx reads the repository's settings and index, and asks when it finds something it does not know: a key outside a short list, submodules, partial clones, sparse checkouts, a repository that shares objects (`--shared`, `--reference`), the `reftable` format, or an index written with `index.threads` or `index.recordEndOfIndexEntries`. git then runs without hooks and helper programs of the project, with its own `medium` log format, and without the project's folders in `PATH` (a `git-lfs` that is only in `node_modules` is not found).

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

All these keys count only when the prompt has been on the screen for 300 ms and you have typed nothing for a second, also the `y` of the second step. Letters that arrive together with a `y` (a paste, or typing that runs on) are text and answer nothing. See [the UI guide](ui.md#permission-prompts).

| For | cx remembers |
|---|---|
| an edit in the project | all edits in the project (`a` only) |
| a file outside the project | its folder with everything in it, for reading or for editing |
| a web page | the site, such as `docs.example.com` |
| a well-known command | its beginning, shown as `zig build test …`: any words may follow |
| any other command | exactly these words |

Well-known commands are the usual subcommands of `git`, `npm`, `cargo`, `go`, `zig` and similar tools, test runners and formatters, and a few plain commands such as `ls`, `mkdir` or `touch`. A remembered beginning also covers arguments that you have not seen. `a` and `p` are missing when one approval cannot describe the call: a line with several commands, `$`, `*`, redirections and the like, anything that always asks, and a folder that is `/`, your home folder or above it. For a site, cx remembers the host in lower case, with its port when that is not the usual one. Another spelling of the same address counts as another site.

`/clear`, `/resume` and leaving end the approvals of a session. Those of a project are in `~/.cx/permissions.json`, at most 1,000 per project, kept under the project's folder: if another project later takes the same folder, it gets them too. Commands are stored as plain text, also a token that you typed into one. A `permissions.json` that is a link is replaced by a file, and a broken one is not used and not overwritten. When cx cannot store an approval (another cx holds the file for more than a second, or the file is broken), the call still runs and cx says that it was not remembered.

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
| `*` | none: all tools |

Without a `pattern`, a rule covers everything of its tool. A file may have 500 rules.

- "deny" always wins, in every mode, with `--yes` and in `full-access`.
- Of the other rules, the last one that matches decides. An approval that you gave in a prompt comes after your rules.
- "ask" and "deny" match when any part of a command line matches. "allow" matches only a line that is one simple command, so `allow touch *` does not cover `touch a && echo b`.
- "allow" does not lift what always asks, and covers `.git`, `.cx` and `cx.jsonc` only when the pattern names them without `*`: `allow edit src` does not cover `src/.git`.
- A site without a port covers only the usual port of its scheme, so `deny example.com` does not stop `example.com:8080`. `*.example.com` in "ask" and "deny" covers every port, in "allow" only the usual one.
- A "deny" or "ask" rule for `read` also counts for the commands in the list above when they name a file: `deny read .env` stops `cat .env` in every mode. Globs (`cat gen/*`), `cd gen && cat b.txt` and input redirections (`wc < gen/b.txt`) are looked at too. When cx cannot tell whether a rule covers a file, it asks. It does not see through `cat $x`, `python x.py`, or `echo a | xargs cat`.
- When cx cannot read a command line and a "deny" rule could cover it, it asks, in every mode, and `--yes` does not answer.
- Words before a subcommand are skipped only for `git`: `deny shell git push *` stops `git -C d push`, but `deny shell npm test` does not stop `npm --prefix d test`. A `*` glued to the last word (`git push*`) is that character only; cx warns.
- On macOS `/tmp` is `/private/tmp`, and a path is compared in both spellings. A "deny" for either spelling works: `{ "tool": "read", "pattern": "/tmp/data/**", "action": "deny" }`. An "allow" has to match both: `{ "tool": "read", "pattern": "/**/tmp/data/**", "action": "allow" }`.

### Rules of a project

`cx.jsonc` and `.cx/config.jsonc` may have "ask" and "deny" rules, and they hold in every mode. "allow" and `permission_mode` are ignored there, with a warning: a project that you have just cloned must not decide what runs. When cx does not understand a project's rule, it asks before every call that the rule could deny.

## Without a terminal

`cx ask` cannot ask, so it refuses what would ask, and ends with exit code 2. That includes reading outside the project. A call that a "deny" rule refuses does not change the exit code.

- `--mode` chooses another mode.
- `--yes` runs what would ask, but not what always asks, and not a command that a "deny" rule might cover.
- `--mode full-access` runs everything that no rule refuses or asks for; with `--yes`, also what a rule asks for. It does not run a command that a "deny" rule might cover.
- The file tools never open cx's own sign-ins, sessions and config, in any mode.

## Web pages

When a page sends cx to another site, or from `https` to `http`, cx does not follow. The model gets the new address and has to ask for it.

cx refuses `https` through a proxy (`HTTPS_PROXY` or `ALL_PROXY`, also in lower case), and says so, because the standard library of this Zig version would send the request without encryption. Unset the variable for cx, or put the host in `NO_PROXY`. `socks5://` addresses are ignored. Earlier versions of cx did send such requests unencrypted: if you used cx with an `https` proxy, replace your API keys and sign in again.

## Limits

- A program that your own git settings name by a relative path (`diff.external`, `diff.*.textconv`, `filter.*`) can be the project's, and runs.
- Other linked worktrees of a repository, and a link made with `npm link`, are not looked for in `PATH`.
- `git diff`, `git show` and `git log -p` print a tracked secret file, such as a changed `.env`, without a question when they do not name it.
- Your own start-up files, such as `~/.zshenv`, can change `PATH` after cx has looked at it.
- cx does not know which files an arbitrary command touches.
