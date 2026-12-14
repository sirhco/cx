# cx M2a: Permissions and Modes Design

## Goal

Let the user decide once instead of every time: permission modes, remembered approvals, and rules, without giving a repository any way to remove a question.

This is the first of three parts of milestone M2 (M2a permissions and modes, M2b compaction, M2c hooks and skills). It refines §6 and R22–R24 of `2026-12-11-cx-architecture-design.md` (the "main spec"), and the parts of R31 and R41 about modes. Where the two differ, this spec governs. The user approved the behaviour below on 2026-12-13.

## Context

**cx today**
- `src/permissions/permissions.zig`: `Effect` (`read`, `write`, `exec`, `net`, `meta`), `Decision` (`allow`, `ask`, `deny`), and `m1Default`: `read` and `meta` run, the rest asks.
- `src/agent/loop.zig` `decide`: calls `m1Default`, returns at once when `Turn.yes` is set, else works out a preview (`tools.preview`) and calls `Surface.askPermission`. It returns the text of the denied result, or null.
- `src/agent/surface.zig` `Surface.askPermission(call, preview)` answers `allow`, `deny` or `deny_noninteractive`. The implementations are in `src/ui/bridge.zig` (waits for the prompt) and `src/cli/ask_cmd.zig` (always `deny_noninteractive`).
- `src/ui/prompt.zig` `Prompt`: shows one permission or question. `y` and `n` count only `guard_ms` (300) after the prompt was shown, and after `quiet_ms` (1,000) without other typing; `y` also needs enough of the call to be on the screen (`legible`).
- `src/ui/footer.zig` `row`: the word `ask` is fixed text. `src/ui/keys.zig` already decodes Shift-Tab (`.tab` with `shift`). `src/ui/commands.zig` `Command`, `parse`, `help_text`: the slash commands.
- `src/config/types.zig` `Config.permission_mode`: a string that nothing acts on. `src/config/load.zig` `load` merges the layers (global, project files from the root down, `CX_CONFIG_CONTENT`) into one value; `sanitizeProject` removes what a project may not set, of the modes only `full-access`. `mergeValues` replaces arrays, except `instructions`, which it joins. `mergeText` validates the types of a layer before `sanitizeProject` runs, so a wrong type in a project's file is a config error today.
- `src/tools/file_tools.zig` `resolve`: makes a path absolute lexically, does not follow symlinks, and allows paths outside the project, except cx's private state. `src/shared/paths.zig` `projectRoot` gives the working folder itself when no `.git` is found, so the project can be the user's home folder.
- `src/tools/state_guard.zig` `Guard`: refuses private files by device and inode (`covers`, `checkOpened`, `checkTarget`, `hides`). A `Guard` is made anew for every tool call. Its header says that `shell` needs no guard because every command needs the user's approval; R12 changes that.
- `src/tools/search/walk.zig` `Walker` and `src/tools/search_tools.zig`: walks; a note says when private state was skipped.
- `src/tools/web_tools.zig` `runFetch`: follows up to 5 redirects, to any host.
- `src/tools/shell_tool.zig`: effect `exec` for all three actions (`run`, `status`, `stop`); runs `$SHELL -c command` (any absolute `$SHELL`, else `/bin/sh`) in the project root.
- `src/tools/patch.zig` `apply_patch`: one call can touch many files.

**fx** (`../fx`, Apache-2.0)
- `src/core/shell_command/command_lex.zig` (1,267 lines; imports only `std`, but for its last test, which uses fx's `fuzz_corpus` and is replaced by cx's own fuzz target): `tokenize_argv`, `pipe_segments`, `redirection_kind`, operator tables.
- `src/core/shell_command/command_effect.zig` (2,726 lines) and `safe_git.zig` (3,353 lines): the read-only classifier and the machinery that makes git safe to run. Both are over cx's 1,500-line limit and tied to other fx modules. They are read for ideas and test cases, not ported.

**otto** (`../otto`, reference only): `crates/otto-permission` has three modes and a list of dangerous patterns.

## Scope and Non-Goals

- In:
  - Modes `ask`, `accept-edits`, `auto`, `full-access`; Shift-Tab, `/mode`, `--mode`, `permission_mode`.
  - Rules in the user's config, "ask" and "deny" rules in project config.
  - Approvals remembered for a session or a project; `/permissions`.
  - Questions for paths outside the project, secret files and dangerous commands.
  - Read-only shell commands that run unasked in `auto`.
  - A redirect of `web_fetch` to another site ends the call.
  - The follow-ups of M1b-2 about private files.
- Out:
  - Hooks, skills and the "trust this project?" prompt (M2c); compaction (M2b); agent rules (M3).
  - A sandbox, or finding out which files an arbitrary command touches.
  - Approvals for all projects from the prompt: the user writes such a rule in `~/.cx/config.jsonc`.
  - Any permission that a project can grant.

## Global Constraints

- Language and toolchain: Zig `0.17.1`. `build.zig.zon` `.dependencies = .{}`: no third-party Zig or C code is linked.
- Platforms: macOS arm64, Linux x86_64, Linux arm64.
- Release binary size: ≤ 5 MiB (macOS arm64, ReleaseSmall, stripped).
- `cx --help` and `cx --version` start in ≤ 5 ms median.
- No source file over 1,500 lines (`scripts/check-file-size.sh`, no exemptions).
- Each `src/<module>/` has a front door `src/<module>/<module>.zig`; cross-module imports target only front doors (`scripts/check-boundaries.sh`). `permissions` depends on `shared` only.
- No telemetry, analytics, crash reporting, or automatic update checks. All HTTP goes through `src/shared/net.zig`.
- No network or blocking disk I/O before first paint.
- Pass allocators explicitly. Every queue, buffer, and log has a hard byte or count cap.
- Secrets never reach logs, sessions, or error messages (redact via `src/shared/secret.zig`).
- Repo-sourced text (AGENTS.md, project config, tool output) is data, never authority. Project config cannot set credentials, a permission mode, or an "allow" rule.
- Code ported from fx keeps its Apache-2.0 header and is listed in `THIRD_PARTY_NOTICES.md` with its source path.
- State lives in `~/.cx/` (override with `CX_HOME`). Env prefix `CX_`.
- No code that can run on a cancellable task swallows `error.Canceled`.
- Every parser of outside bytes has a fuzz target registered in `tests/fuzz/targets.json`.
- `task ci` passes before every commit.

## Requirements

**Modes**
- R1. The modes decide as in this table when nothing else applies (R6). "Project" is the project root with symlinks resolved. "Read" is `read`, `glob`, `grep`; "edit" is `write`, `edit`, `apply_patch`.

  | | `ask` | `accept-edits` | `auto` | `full-access` |
  |---|---|---|---|---|
  | Read in the project | run | run | run | run |
  | Edit in the project | ask | run | run | run |
  | Read-only command (R12) | ask | ask | run | run |
  | Other command, `web_fetch` | ask | ask | ask | run |
  | Read or edit outside the project | ask | ask | ask | run |

  `todo`, `question`, `read_tool_result`, and `shell` with `action` `status` or `stop` run in every mode. A `web_search` tool, if there is one, decides as `web_fetch`. When the project root is the user's home folder, a folder above it, or `/`, edits count as outside the project everywhere.
- R2. In `accept-edits` and `auto`, and under an approval for edits (R16), an edit still asks when its target is `.git` or below it, `cx.jsonc`, or `.cx` or below it, in any folder. It asks when the path as given or the path with symlinks resolved is such a target. Names compare without regard to ASCII case, and letters that a file system takes for ASCII ones, such as the long s, count as these.
- R3. The mode at the start is `--mode <mode>` (for `cx` and `cx ask`), else `permission_mode` from the user's config or `CX_CONFIG_CONTENT`, else `ask`. An unknown mode in the arguments is a usage error; in the user's config it is a config error that names the file.
- R4. In the UI, Shift-Tab goes `ask` → `accept-edits` → `auto` → `ask`; from `full-access` it goes to `ask`. It does nothing while a prompt or a list is open. `/mode` shows the modes as a list, `/mode <mode>` sets one. `full-access` is reachable only through `/mode`, where it asks for confirmation first, `--mode`, the user's config, and `CX_CONFIG_CONTENT`.
- R5. The footer shows the current mode, `full-access` in red. A change applies from the next decision on, also within a running turn. A prompt that is already open stays open. `/clear` and `/resume` keep the mode. The mode is not stored in the session.

**Deciding**
- R6. The targets of a call are: every path a file tool names (for `apply_patch` every file it adds, changes, deletes, and both ends of a move), the command, or the host. For each target the first of these that applies decides:
  1. any rule with "deny" in the user's or the project's config matches: the call is denied, in every mode. No later rule lifts a deny;
  2. a "deny" rule may match but cx cannot tell (R21, R22): ask, in every mode, with the reason "unverified";
  3. the target is dangerous (R10, R11) and the mode is not `full-access`: ask, with the reason "danger";
  4. the last matching rule of the project's config is "ask": ask, in every mode;
  5. the last match in the list [user's config rules, approvals of the project, approvals of the session] decides;
  6. the mode decides (R1, R2).

  A call gets the strictest result of its targets: deny, then ask, then run. Among asks, the reason "danger" is reported before "unverified", and both before any other.
- R7. A decision is a pure function of its inputs: rules, approvals, mode, and the facts about the call. Everything read from disk is collected before.
- R8. A denied result tells the model what denied the call: the user; the user's rule; the project's rule with its pattern, sanitized and cut to 200 bytes; nobody to ask (rerun with `--yes` or another mode; only `--yes` when a rule asks); nobody to ask about a danger (`--yes` does not approve it) or about "unverified" (only the user can allow it), with `--yes` or without; or lack of memory or file handles.
- R9. When a path cannot be resolved, so that cx cannot tell whether it is inside the project, it counts as outside. The file tools take `..` out of a path by its text and open what is left. A command, git, and the text of a symlink reach the system as they are, which follows a symlink before a `..` after it; their paths are judged the same way.

**Dangerous**
- R10. Secret files are names that match, without regard to ASCII case: `.env`, `.env.*` except `.env.example`, `.env.sample` and `.env.template`, `*.pem`, `*.key`, `id_rsa*`, `id_ecdsa*`, `id_ed25519*` except names ending in `.pub`, `.netrc`, `.git-credentials`, `.pypirc`, `~/.npmrc`, and everything under `~/.ssh`, `~/.aws`, `~/.gnupg`, `~/.kube`, `~/.docker`, `~/.config/gcloud` and `~/.config/gh`. A name that starts with `.env` and a glob character (`.env*`, `.env?`, `.env[`) counts as one, because a command gets what it becomes; other globs do not.
  - For read and edit tools the name is checked as given and with symlinks resolved.
  - A command is dangerous when one of its words, a part of a word after `:`, `=` or `@`, what is glued to a short option (`-T.env`, `-nf.env`), or a redirection target names a secret file or cx's private state (`Guard.covers`), as given or with symlinks resolved. The pattern of `grep` is no file name: `grep -n event.key k.js` is not dangerous. A word that cannot be examined, such as a long commit message, is not dangerous for that reason; its name still counts. At most 1,024 different names are looked at; with more, a line that is one or more plain commands as in R12 is dangerous as "too long to check". In R12 an operand that is a path and cannot be examined makes the command not read-only.
  - A limit: `git diff`, `git show` and `git log -p` (R13) also show what is in tracked files with such names, when the command does not name them.
  - An instruction file that the project has or names (`AGENTS.md`, `instructions` in its config) is left out of the prompt in every mode, with one warning, when it is a secret file or a "deny" rule for `read` covers it, by the path as given or by the path of the file that was opened, or when a symlink on the way to it has the name of a secret file; a hard link with another name is not recognised. It is also left out when the opened file is private state (R19), or when the guard cannot tell. Those of the user's own config are not judged.
  - `glob` lists the names of secret files. `grep` does not open them during a walk, and says so in its result.
- R11. Dangerous commands are: `rm` with both a recursive and a force option; `sudo`, `doas`, `su`; `git push` with `-f`, `--force`, `--force-with-lease`, `--mirror`, `--delete`, `-d`, or a refspec that starts with `+` or `:`; `git clean` with `-f` or `--force`, or with `clean.requireForce` set to anything but true by `-c`, or set by `--config-env`, before it; `find` with `-delete` in its expression; a shell (`sh`, `bash`, `zsh`, `dash`, `fish`, `ksh`) that reads a pipe; `mkfs*`; `dd` with `of=/dev/…`; `chmod` whose mode, the first operand, has `777`, `a+w`, or `o+w`.
  - Every simple command of the line counts, also inside `$(…)`, backquotes, double quotes with either, `( )`, `{ }`, and after the reserved words of `if`, `for`, `while`, `until` and `case`.
  - Variable assignments before a program, and git's global options (`-C d`, `-c k=v`, `--git-dir …`) before its subcommand, are skipped. Bundled short options count (`-fu`, `-rf`), but not the value of `-o` of `git push` or of `-e` of `git clean`. `git clean -f` counts also with `-n`, though git then deletes nothing, as a later `--no-dry-run` takes the `-n` back. `-delete` does not count as the value of a test (`find . -name -delete`) or in a command that `find` starts. git's config files and interactive `git clean -i` are not looked at. A program counts with or without its folder.
  - cx looks behind the wrappers `env`, `command`, `exec`, `eval`, `nohup`, `nice`, `time`, `timeout`, `setsid`, `xargs`, `sudo`, `doas`, `su` (with `-c`), `find` (with `-exec`, `-execdir`, `-ok`, `-okdir`: the words up to a `;`, a `+` after `{}`, or the end, each time), and into the string given to a shell's `-c`, down to 4 levels. Options of wrappers and shells that take a value are skipped with it (`bash -o pipefail -c …`, `time -p`, `timeout --signal KILL 5`, `sudo -u b`). `sudo` with `-e` or `-l` starts nothing. Below 4 levels any word may be the program.
  - Comments are no commands, and the text of a here-document only when some command of the line is a shell that runs its input; quotes in them do not count; substitutions in an unquoted here-document are commands. A variable or substitution in the place of the program may stand for nothing, so the words after it count as a command too. Elsewhere in a command the words are judged as written and also with everything expanded taken out: `rm $x-rf y` is dangerous, but a refspec counts as starting with `:` only as written, so `git push o $b:main` is not; a word that only then looks like short options counts when all its letters are options of the program, so `git push o $USER-feature` is not; and a shell that reads a pipe is judged only as written, so `x | bash $script` is not. Everything in a group, loop or `-c` text after a `|` reads the pipe, but not what `xargs` starts, as `xargs` reads it itself.
  - A line that cannot be parsed is split at blanks, quotes and the characters `( ) { } ; & | < > $` and backquote, with braces in it also at commas, and a simple command is taken to start at each piece, without a `=` or `!` in front. When it has braces, or a quote or a joined line inside of a word, it is split a second time with quotes, backslashes, joined lines, braces and their commas taken out instead. A line with more than 8,192 commands, or more than 1 MiB of text when nested text is counted each time it is read, is dangerous as "too long to check".

**Read-only commands**
- R12. A command is read-only only when all of this holds; otherwise it is an "other command":
  - The shell that will run it (`$SHELL`, else `/bin/sh`) is `sh`, `bash`, `dash`, `ksh` or `zsh` by its name. fish quotes differently.
  - It runs in the foreground, has at most 8,192 bytes and no line break, and the parser understands it completely.
  - It has at most 8 simple commands joined by `|`, `&&` or `;`, without subshell, group, reserved word, variable assignment, or redirection other than `2>&1` and `2>/dev/null`.
  - `$` and backquote occur only inside single quotes or after a backslash. Glob characters (`*`, `?`, `[`) and braces occur only quoted or escaped. An unquoted `~` at the start of a word is only `~` or `~/…`, and is replaced by the home folder before any check. No unquoted word starts with `=` or `#`.
  - Each program is written without a folder, is in the table below, and has only the options listed, spelled as listed. Short options without a value may be bundled. `--` is accepted.
  - Every operand that is a path is inside the project with symlinks resolved, and no word is dangerous by R10. All operands are paths except those of `echo`, `uname`, `which`, `basename`, `dirname`, the pattern of `grep`, and git's (R13). The first operand of `grep` is its pattern only when no `-e` occurs anywhere in that command; otherwise every operand is a path. An option after the first operand counts as an option and also as a path, with its value, because not all systems read options there. `-` is the input for `cat` and `grep`, and a path for the others. A folder is allowed only for `ls`, `stat` and `file`.
  - The program found through `PATH` (for a line with git, the one of R13) is not inside the project. A folder with its name does not count, as a shell passes over it.
  - `BASH_ENV`, `ENV` and `ZDOTDIR`, where they are set, are absolute paths outside the project without `$` or backquote: the shell runs what they name. A limit: the user's own start-up files, such as `~/.zshenv`, can change `PATH` after cx looked at it.

  | Program | Options |
  |---|---|
  | `ls` | `-a -A -l -h -1 -t -r -S -F -G -R -d -i -n -p -s` |
  | `pwd` | `-L -P` |
  | `cat` | `-n -b -s -e -t -v -A -E -T` |
  | `head` | `-n N`, `-c N`, `-N`, `-q -v` |
  | `tail` | `-n N`, `-c N`, `-N`, `-q -v -r` |
  | `wc` | `-l -w -c -m -L` |
  | `file` | `-b -h -i -I --mime-type` |
  | `stat` | `-x -L` |
  | `which` | `-a` |
  | `echo` | `-n -e` |
  | `uname` | `-a -s -m -r -n -p -v` |
  | `basename`, `dirname`, `true` | none |
  | `grep` | `-n -i -v -c -l -L -w -x -o -q -s -h -H -E -F -G`, `-A N`, `-B N`, `-C N`, `-m N`, `-e PATTERN` |

- R13. `git` is read-only with one of these subcommands directly after it and only these options:

  | Subcommand | Options |
  |---|---|
  | `status` | `-s --short -b --branch --long --porcelain --porcelain=v1 --porcelain=v2 -u -uno -unormal -uall --ignored --show-stash -z` |
  | `diff`, `show`, `log` | `-p -u --patch -s --no-patch --stat --shortstat --numstat --name-only --name-status --summary -U<n> --unified=<n> -w -b --word-diff --color --no-color -M -C --diff-filter=<x> --no-ext-diff --no-textconv -z -R` |
  | `diff` also | `--cached --staged --merge-base` |
  | `show`, `log` also | `--oneline --graph --decorate --no-decorate --abbrev-commit --date=<x>`, `--format=<x>` and `--pretty=<x>` without a signature field: `%`, then at most one of `+`, `-` and space, then `G`. A value without `%` is one of git's own names: `oneline`, `short`, `medium`, `full`, `fuller`, `reference`, `email`, `mboxrd`, `raw`; another can be a `pretty.*` of the user's settings |
  | `log` also | `--all --branches --tags --remotes -n N -<n> --max-count=<n> --skip=<n> --since=<x> --until=<x> --author=<x> --grep=<x> -i --merges --no-merges --first-parent --reverse --follow -S<x> -G<x>` |
  | `rev-parse` | `--abbrev-ref --short --short=<n> --verify -q --show-toplevel --show-prefix --git-dir --git-common-dir --is-inside-work-tree` |
  | `branch` | `-a -r -v -vv --list --show-current --no-color`; other operands only with `--list`, before any `--` |

  An operand that is absolute, starts with `~` or `:`, or has a `..` path component is refused; `a..b` and `a...b` are ranges and allowed. An operand that is also the name of something on disk has to be in the project as in R12.

  It also needs a repository that cannot start another program through these commands:
  - The git folder is `.git` in the project, or the folder a `.git` file there names. Both belong to the user. Without a `commondir` file the git folder is in the project and is the common folder, too. With one, the git folder is `worktrees/<name>` in the folder that `commondir` names, and its `gitdir` file points back to this project, as `git worktree add` makes it.
  - Nothing in the common folder, in which the one of a linked worktree is too, is a symlink or a special file, except in `hooks`, `modules` and `annex`, which these commands do not use, in other folders of `lfs` than those named next, and in the folders of single objects (`objects/ab`), whose content git checks against the name. `lfs`, what is directly in it (`lfs/objects`, `lfs/tmp`), and two levels below `lfs/objects` (`lfs/objects/ab/cd`) count, because the user's LFS filter, which `git status` and `git diff` start, writes there. With more than 20,000 names to look at, the command is not read-only. `objects/info/alternates` and `http-alternates` name no other folder.
  - `config` in the common folder and `config.worktree` in the git folder, each at most 256 KiB, hold only these keys: `core.` `repositoryformatversion`, `filemode`, `bare` (false), `logallrefupdates`, `ignorecase`, `precomposeunicode`, `symlinks`, `autocrlf`, `eol`, `safecrlf`, `abbrev`, `quotepath`, `untrackedcache`, `hookspath` (hooks are off for these commands, see below); `remote.*.` `url`, `pushurl`, `fetch`, `tagopt`, `prune`, `gh-resolved`; `branch.*.` `remote`, `merge`, `rebase`, `description`, `pushremote`, `vscode-merge-base`, `github-pr-owner-number`, `gh-merge-base`; `user.` `name`, `email`, `signingkey`; `pull.rebase`, `pull.ff`, `fetch.prune`, `push.default`, `push.autosetupremote`, `init.defaultbranch`, `merge.conflictstyle`, `diff.algorithm`, `color.ui`, `gc.auto`, `maintenance.auto`, `maintenance.strategy`, `rerere.enabled`, `commit.gpgsign`, `tag.gpgsign`, `lfs.repositoryformatversion`, `extensions.objectformat`, `extensions.worktreeconfig`. Any other key, an include, or a file that cannot be read or parsed means "not read-only".
  - `HEAD` in the git folder is a regular file that names a ref or a commit, and `objects` and `refs` in the common folder are folders. Without them git takes the project for no repository, and `git diff` compares any two files.
  - There is no executable `post-index-change` in the common folder's `hooks`. The other hooks are not started by these commands.
  - The index (at most 32 MiB) has no submodule entry (mode 160000), and cx can read it completely. No name in it is longer than 4,096 bytes, starts with `/`, or has an empty, `.`, `..` or `.git` part (any letter case): git does not check them when it reads the index, and `git diff` shows the file that they lead to. git would otherwise read the settings of the submodule. A split index means "not read-only", and so does a name whose length is not the one its entry states, as git goes by that length, and an `EOIE` or `IEOT` extension, which git writes only when `index.threads` or its own setting asks for it.

  A git command that runs because it is read-only gets these variables, so that git uses the repository that cx checked and does not write the index: `GIT_DIR` (the git folder), `GIT_WORK_TREE` (the project root), `GIT_OPTIONAL_LOCKS=0`, `GIT_NO_LAZY_FETCH=1` (no transport for a missing object), and through `GIT_CONFIG_COUNT`, `GIT_CONFIG_KEY_n` and `GIT_CONFIG_VALUE_n`, after any such entries the user's environment has, `diff.autoRefreshIndex=false`, `core.fsmonitor=false`, `core.hooksPath=/dev/null`, `diff.submodule=short`, `status.submoduleSummary=false`, `log.showSignature=false`, `format.pretty=medium`, and `gpg.program`, `gpg.openpgp.program`, `gpg.x509.program` and `gpg.ssh.program` as `/dev/null`, as `branch.sort=signature` starts them, too. With other values in the user's own settings git would start a program that the project has: one with a relative name, or one that the settings of a submodule name, also of one that only a commit names. All other variables that start with `GIT_` are taken out, as they choose other repositories, objects, settings, programs or files to write to, except `GIT_CONFIG_GLOBAL`, `GIT_CONFIG_SYSTEM`, `GIT_CONFIG_NOSYSTEM` and `GIT_ATTR_NOSYSTEM`, which stand for the user's own settings. A limit: a program that the user's settings name relative to the project in `diff.external`, `diff.*.command`, `diff.*.textconv` or `filter.*` is started; no setting turns these off.

  git looks for the programs of the user's filters, such as `git-lfs`, in all of `PATH`, so a name without a folder is the user's own program only when no folder of the project is in there (`node_modules/.bin` often is). The whole line therefore gets a `PATH` without the entries that are empty, relative, inside the project with symlinks resolved, or cannot be resolved; the others keep their order. For a linked worktree, entries in the repository's main folder are taken out, too: the folder that has the common folder as its `.git`, or else the common folder itself. R12's check for a line with git looks in this `PATH`. When nothing is left, the command is not read-only. Limits: other linked worktrees of the repository are not looked for, nor is a link to a file of the project in a folder outside of it.

**Remembered approvals**
- R14. The prompt offers, besides `y` (once) and `n`: `a` (this session) and `p` (this project), each only where it can be used (R15–R17). After `a` or `p` the prompt shows exactly what will be remembered and for how long; `y` stores it and allows the call, `n` and Esc go back to the first question. The call is allowed only after that `y`. For a call with several targets they are offered only when the one approval shown would let the whole call run; a call that is dangerous or "unverified" has no offers.
- R15. For a command, `a` and `p` are offered only for one simple command that meets R12's conditions on the shell, parsing, `$`, backquote, glob characters, braces, `~`, assignments and redirections (background runs included), whose text given to `eval` or a shell's `-c` is parsed as well, and that is not dangerous. What is remembered is one of two forms:
  - **Start of the command**, shown as `zig build test …`: the program and the subcommand words that directly follow, at most 3 words in all, then any arguments. A subcommand word starts with a letter and has only letters, digits, `-`, `_` and `:`. This form exists only for:
    - these programs with one of these subcommands:

      | Program | Subcommands |
      |---|---|
      | `git` | `add commit push pull fetch status log diff show branch checkout switch merge stash tag restore rev-parse` |
      | `npm`, `pnpm`, `yarn`, `bun` | `install ci add remove test`; `run` with the script's name |
      | `cargo` | `build test check clippy fmt doc bench run` |
      | `go` | `build test vet fmt mod` |
      | `zig` | `build fmt` |
      | `uv` | `sync add remove lock` |
      | `pip` | `install list show` |
      | `dotnet` | `build test restore` |
      | `swift` | `build test` |
      | `gh` | `pr issue run repo`, with a third word |
      | `task`, `make`, `just`, `gradle` | any word (the targets of the project) |

    - `pytest`, `jest`, `vitest`, `tsc`, `eslint`, `prettier`, `ruff`, `mypy`, `rustfmt`, `gofmt`: the program alone;
    - `ls`, `cat`, `head`, `tail`, `wc`, `file`, `stat`, `grep`, `du`, `df`, `mkdir`, `touch`: the program alone. The approval covers only commands whose operands are all inside the project, judged as in R12; it is offered only for such a command. For `grep` it covers no search through folders, which would read files that nobody named: none with a folder as operand, `-r`, `-R` (also in a bundle), `-d` with another value than `skip` or `read`, or `--recursive`, `--dereference-recursive` or `--directories`, also shortened. For these the exact words are offered, if the operands are in the project. Nothing is offered for, and the approval does not cover, an option that names a list of files: `--files0-from` of `wc` and `du`, also shortened, and `-f` and `--files-from` of `file`.
  - **The exact words**, for everything else: every other program or subcommand, and every program written with a folder or with an option before its subcommand.

  An approval in the exact form matches a command with the same words. An approval in the start form matches a command whose own form would be the start form and whose words begin with the remembered ones. Words compare after quotes are removed. So `npm run build …` never matches `npm exec x`, and `zig build …` matches `zig build test`.
- R16. For an edit in the project, `a` remembers "all edits in this project" for the session; `p` is not offered. For paths outside the project, `a` and `p` remember a folder with everything below it, separately for reading and editing: the target itself if it is a folder, else the folder that holds it. What is shown, stored and later compared is the path with symlinks resolved. They are not offered when that folder is `/`, the user's home folder, or a folder above either, and for editing not when it holds the project. Neither covers the targets of R2, and a folder for editing covers nothing in the project.
- R17. For `web_fetch`, `a` and `p` remember the site: the host in lower case without a trailing dot, as the code that makes the request parses it, from the same argument as that code reads, with its port if that is not the scheme's own.
- R18. Approvals of the session live in memory and end with `/clear`, `/resume` and the process. Approvals of a project are kept in `<CX_HOME>/permissions.json`, keyed by the project root with symlinks resolved: at most 1,000 per project and 1 MiB in all, mode 0600, replaced atomically under a lock so that two cx processes do not lose each other's entries. A file that cannot be parsed or is not a regular file gives a warning, counts as empty, and is not overwritten. If an approval cannot be stored, the call still runs and the UI says that it was not remembered.
- R19. `permissions.json` and its lock and temporary files are private state (`state_guard`): no file tool opens them. In the UI a call of a file tool that names private state is refused by the tool without a question; `cx ask` ends as for any call that needs one.
- R20. `/permissions` lists the mode, the approvals of the session and of the project, and the rules of the user's and the project's config with their source. The user can choose an approval to remove it, which takes effect at once.

**Rules**
- R21. `permissions` in a config file is a list of `{"tool", "pattern", "action"}`: at most 500 in the user's config, 500 in `CX_CONFIG_CONTENT`, and 500 in all files of a project together. `tool` is `read`, `edit`, `shell`, `web` or `*`; `action` is `allow`, `ask` or `deny`; `pattern` is at most 1,024 bytes and optional, which means "everything".
  - `read`, `edit`: a glob as in `.gitignore` files without `!`, relative to the project root, or absolute, or starting with `~/`. Only an absolute or `~/` pattern matches outside the project. The path is compared as given and with symlinks resolved: "allow" needs both to match, "ask" and "deny" need one. "allow" never covers the targets of R2 unless its pattern names them without a glob character. A pattern for a folder above them does not name them, nor does one for a name inside them, such as `config` for `.git/config`.
    "Deny" and "ask" rules for `read` also count for commands that cx knows to read: for every simple command of a line, found as in R11 and with any shell, the files of each program of the table in R12, also written with a folder or with options that the table does not have, and for any program the files of its input redirections (`<`, `<>`). They are compared as given and as the system opens them, wherever they are, in every mode: `deny read .env` stops `cat .env || true` in `full-access`, too.
    - A word with glob characters or braces is compared with the pattern part by part. `cat gen/*` matches `gen/`. `ls *`, `cat .e*` and `cat g{en,x}/b.txt` may match, where `ls *.zig` cannot be `gen` or `.env`. As in a shell, `*` is no name that starts with a dot. `cat *` and `cat other/*` do not match `gen/`: that one of the names there can be a folder `gen` does not count. For `ls` and a `grep` that searches through folders it does count with `*` in the project itself.
    - Of a word with `$` or a backquote only the folder written before it counts: `cat gen/$x` matches `gen/`. `cat "$f"` and `cat $d/b` match nothing. This is a limit, as with `python` below. A `~` at the start of a word is the home folder, and `~name` is not known.
    - After `cd` with a folder that is written out, names count from there: `cd gen && cat b.txt` matches `gen/`. When the `cd` may not have run (in a subshell, a pipe, a branch, or to a folder that does not exist), or when it is not known where it leads, names count from the folders before and after it, and a match is one that may match. After a `cd`, `ls` and a `grep` that searches through folders read the current folder when they name no file: `cd gen && ls` matches `gen/`.
    - A rule that may match, one that matches only a guess in a line that cannot be parsed, and every rule when a line has more than 1,024 such files, is one of R6 step 2; an "ask" rule then matches.
    - This is so only for files that the line names: not for what `grep -r` or `ls -R` finds in a folder above, for git's operands (R13), or for other programs, such as `python`.
    - "Allow" rules for `read` and approvals of folders allow no command, and rules for `edit` do not reach commands. Between rules and approvals the order is that of R6.
  - `shell`: words; a last word `*` stands for any further arguments. "ask" and "deny" match when any simple command of the line matches, found as in R11. A command that matches only with everything expanded taken out, such as `rm $x -rf y` for `rm -rf *`, is one that may match (R6 step 2), and an "ask" rule does match it. "allow", with or without a pattern, matches only a line that is one plain command as R15 requires; a pattern the user writes may name any program, also one that R15 remembers only by its exact words. If a line cannot be parsed, every "deny" rule for `shell` may match it (R6 step 2), and every "ask" rule does.
  - `web`: a site as in R17, or `*.` and a domain, which covers the domain and everything below it. Without a port, both cover every port in "ask" and "deny", and only the scheme's own in "allow". With a port they cover that port, also when it is the scheme's own (`a.com:443` covers `https://a.com`). An "ask" or "deny" for port 443 is one that may match (R6 step 2) an `http` address without a port, as R24 follows a redirect to `https` on the same host. An IPv6 address may be written with or without brackets; with a port it needs them. Approvals (R17) stay exact: a site with its port.
  - `*`: an "ask" or "deny" with the pattern `*` is one without a pattern: it covers everything, also sites and paths outside the project.
  - A walk of `grep` or `glob` leaves out files for which a `read` rule of either config gives "deny", and `grep` those for which the project's rules or the user's last matching rule give "ask"; the result says so.
- R22. `permissions` in the user's config and in `CX_CONFIG_CONTENT` is joined in the order of the layers, and the same for the project's files, in two separate lists.
  - In project config, "allow" rules and any `permission_mode` are ignored with a warning that names the file.
  - An invalid rule in the user's config is a config error.
  - A project can never make cx fail to start through `permissions`. A rule that cx cannot understand and that is not clearly an "allow" counts as a "deny" that may match (R6 step 2) for the tool it names, for all tools if that is unclear, with a warning. The same holds for a pattern that is too long, for rules past the 500th, for a `permissions` that is not a list, and for all tools when a key in the file is there twice, of which the last one counts.

**Headless and web**
- R23. `cx ask` without `--yes` denies every call that would ask, with exit code 2, as today; that now includes reading outside the project. `--yes` allows every call that would ask, except for the reasons "danger" and "unverified", which are denied with exit code 2. `--mode full-access` lifts "danger", with or without `--yes`; nothing in `cx ask` lifts "unverified".
- R24. When `web_fetch` is redirected to another site (R17), or from `https` to `http`, it does not follow. The result gives the new address and tells the model to call `web_fetch` with it, which decides anew. Other redirects, among them `http` to `https` on the same host with the schemes' own ports, are followed as before, at most 5.

**Follow-ups of M1b-2**
- R25. When a path cannot be examined because of a system error, the message names that error and does not mention private state. A walk says that it skipped private state only when it did.
- R26. On Linux, with the project and `CX_HOME` as separate mounts of one file system, `sessions/` is walked at most once per session for the private-state check, and again only when the mounts or `sessions/` itself changed. An entry that vanishes during that walk does not make the check fail.
- R27. Tests fail when any of these is removed: grep's check of the opened file, the hard-link check in `Guard.checkOpened`, the handling of `error.Canceled` in the guard.
- R28. No unit test fails only because the machine is slow: the test "cancel during sleep returns cancelled within 200 ms" in `src/gateway/stream.zig` shows by other means than 200 ms of wall-clock time that the wait was cut short.

**Documentation**
- R29. `docs/permissions.md` describes modes, rules, approvals, what is dangerous and the limits; `docs/ui.md`, `cx --help`, `/help`, `schema/config.json` and `README.md` match. In the main spec, R22–R24, R31, R41, their acceptance lines and §6 point to this spec and contradict it nowhere.

## Design

### Units

| File | What it does | Depends on |
|---|---|---|
| `src/permissions/permissions.zig` | front door; `Mode`, `Effect`, `Decision`, `Rule`, `Approval` | the files below |
| `src/permissions/decide.zig` | `decide(Policy, []const Target) Verdict`, pure (R6, R7) | — |
| `src/permissions/globs.zig` | R21: whether a word with glob characters can be what a pattern names | none |
| `src/permissions/patterns.zig` | matching of paths, commands and hosts (R15, R21) | `shared`, `command.zig` |
| `src/permissions/command_lex.zig` | fx's lexer, ported with its licence header | `std` |
| `src/permissions/command.zig` | a command line as simple commands; wrappers; `understood` flag | `command_lex.zig` |
| `src/permissions/danger.zig` | R10, R11 | `command.zig` |
| `src/permissions/read_only.zig` | R12: the table, options and operands | `command.zig` |
| `src/permissions/git_repo.zig` | R13: judges the bytes of git's settings and index; no I/O | `std` |
| `src/permissions/suggest.zig` | R14–R17: what `a` and `p` would remember, and its text | `command.zig` |
| `src/permissions/store.zig` | R18: `permissions.json` | `shared` |
| `src/agent/gate.zig` | collects the facts of a call, calls `decide`, asks the surface, stores an approval; replaces `decide` in `loop.zig` | `permissions`, `tools` |
| `src/tools/command_reads.zig` | R21: the files that a command line reads | `targets.zig`, `state_guard.zig`, `permissions` |
| `src/tools/targets.zig` | the targets of a call: paths as given and resolved, command, host; examines the words of a command (real paths, `Guard.covers`, `PATH`, shell, git's files) | `tools` files, `permissions` |
| `src/ui/permission_commands.zig` | `/mode` and `/permissions` | `permissions` |

Existing files that change:

| File | Change |
|---|---|
| `src/config/types.zig`, `load.zig`, `schema.zig` | R3, R21, R22: `Config` gets the two lists. For a project layer, `permissions` and `permission_mode` are taken out and judged before `validateTypes` runs, so they cannot cause an error |
| `src/cli/cli.zig`, `ui_cmd.zig`, `ask_cmd.zig` | R3, R23: `--mode` |
| `src/tools/tool.zig` | `Context` gets the decided real paths, the rules a walk must respect, and whether the command was decided as read-only, with the git folder that was checked |
| `src/tools/file_tools.zig`, `patch.zig` | compare what was opened with the decided path; R25 |
| `src/tools/search_tools.zig`, `search/walk.zig` | R10, R21 for walks; R25, R27 |
| `src/tools/state_guard.zig` | R19, R25–R27. The answer of the walk over `sessions/` is kept in `tools.State`, which lives as long as the session, under a mutex; each `Guard` gets a pointer to it. The header's sentence about `shell` is corrected |
| `src/tools/shell_tool.zig` | sets R13's variables for a line decided as read-only |
| `src/tools/web_tools.zig` | R24 |
| `src/gateway/stream.zig` | R28 |
| `src/agent/loop.zig`, `surface.zig` | use `gate.zig`; new answers |
| `src/ui/bridge.zig`, `prompt.zig`, `footer.zig`, `app.zig`, `commands.zig`, `run.zig` | R4, R5, R14, R20 |

### Data

```zig
pub const Mode = enum { ask, accept_edits, auto, full_access };
pub const Target = struct {
    kind: enum { read, edit, command, web, meta },
    /// For messages and prompts.
    text: []const u8,
    inside: bool,          // read, edit: in the project, symlinks resolved
    guarded: bool,         // edit: a target of R2
    dangerous: bool,       // R10, R11
    read_only: bool,       // command: R12, R13
    reads: []const Read,   // command: the files that it reads, for R21
    // what rules and approvals are compared with, per kind
    subject: Subject,
};
pub const Policy = struct {
    mode: Mode,
    user_rules: []const Rule,
    project_rules: []const Rule,
    project_approvals: []const Approval,
    session_approvals: []const Approval,
};
pub const Verdict = struct {
    decision: Decision,    // allow, ask, deny
    why: Why,              // danger, unverified, rule and its source, outside, mode
    target: usize,         // the target that decided
};
```

The state that outlives a call (mode, approvals, the loaded store) is one `permissions.State`, owned by `Runtime` next to `tool_state`. The UI changes it from its own task while a turn reads it, so its fields are read and written under its mutex, and `gate.zig` takes a copy of the lists for each decision.

### Flow of a call

1. `gate.zig` asks `tools/targets.zig` for the targets. Arguments that do not decode have no targets: the call runs and the tool reports the error, as today.
2. For a command, `permissions` first parses the line and returns the words to examine; `targets.zig` examines them and hands the facts back. Paths are resolved to their real path; for a path that does not exist, its deepest existing folder is resolved. `permissions` gets finished facts and does no I/O, except in `store.zig`; `targets.zig` reads git's files and hands their bytes over.
3. `decide` gives the verdict. "allow" runs the call, "deny" gives the denied result (R8).
4. "ask" with `--yes`: allowed, unless `why` is danger or unverified. Otherwise the preview is worked out and `Surface.askPermission` is called with the call, the preview, the reason, and the offers for `a` and `p`.
5. The answer is `allow`, `deny`, `deny_noninteractive`, or `allow_always{session|project}`. For the last, the approval that was offered is stored, then the call runs.
6. Calls of a batch are decided in the order of the calls. An approval counts for the later calls of the same batch.

**Between the decision and the run.** A path could change its meaning after it was decided. The tools therefore open files through the existing checked functions, and compare the real path of what they opened with the decided one, which `gate.zig` puts into `tools.Context`; if it differs, the call fails with a message to try again. Commands cannot be checked this way; that window is accepted.

### Prompt

```
Allow shell?
  zig build test -Dfilter=ui
y once · a this session · p this project · n no
```

After `p`:

```
Allow from now on in this project?
  zig build test …
y remember and run · n back
```

- The reason comes after the first line when it is not simply the mode: `outside the project`, `secret file`, `dangerous: rm -rf`, `this project's config asks`. With a dangerous call, `a` and `p` are missing.
- `a` and `p` follow the rules for `y`: 300 ms, one second without other typing, enough of the call on the screen. This holds for the `y` of the second step too: the key that opened it counts as typing. A `y` waits 50 ms before it acts: when a letter follows by then, also after line breaks, all of it is text, like letters that come together. After Esc or Ctrl-C nothing is stored any more. What will be remembered is always shown in full; if the window is too small for that, `y` does not work and the prompt says so.
- The keys row wraps in narrow windows instead of losing `n`.

### Errors

- Config: as in R22. A project can never make cx fail to start through `permissions`.
- Store: as in R18.
- Out of memory while deciding: the call is denied.
- A cancel while facts are collected ends the turn as cancelled.

### Testing

- `decide`, `danger`, `read_only`, `patterns`, `suggest`: tables of cases. `decide` also runs over all combinations of mode, kind, the facts, and the last match of each list, and checks these rules: a deny always denies; no approval and no project rule turns an ask into a run; `full-access` still honours deny and the project's ask.
- Fuzz targets: `permission_command` (the parser never reports a line as understood that the same text with quotes removed splits differently; no crash), `permission_patterns`, `git_config`, `git_index`, `permission_store`, `permission_rules`.
- `read_only` against real shells: for each line in a corpus that is called read-only, the test runs it in a copy of a project and compares the tree before and after, `.git` included.
- e2e with the fake provider and the pty harness: modes, Shift-Tab, the two-step approval, `/permissions`, two processes that store at once, `cx ask` with `--mode` and `--yes`.

## Acceptance Criteria

- R1 → a table test covers every cell in `decide.zig`; an e2e test edits a file unasked in `accept-edits`, and runs `ls` unasked in `auto` but not in `ask`; with the home folder as project, an edit asks in `auto`.
- R2 → unit test: in `auto`, edits of `.git/config`, `sub/.git/hooks/x`, `.GIT/config`, `cx.jsonc`, `.cx/config.jsonc` and of a symlink `notes -> .git/config` ask, `.gitignore` runs.
- R3 → e2e: `--mode` wins over config; `cx ask --mode nope x` exits 1 with a usage message; `"permission_mode":"nope"` in the global config gives an error that names the file.
- R4 → pty test: three Shift-Tabs go around; `/mode full-access` changes nothing until it is confirmed; with an open prompt Shift-Tab changes nothing.
- R5 → pty test: the footer shows each mode; after a switch to `accept-edits` in a running turn the next edit runs unasked; after `/clear` the mode is the same.
- R6 → table test of each step against each later one; of a deny followed by a wider "ask" or "allow"; of `rm x; git status` with `deny rm *` then `ask git *`; of a patch with one allowed and one denied file; and of a patch with `/data/f` and `.env`, in both orders, which reports "danger".
- R7 → `decide.zig` takes no `io`; the test over all combinations passes.
- R8 → unit test: each of the texts R8 names; a pattern with control bytes and 300 bytes is sanitized and cut.
- R9 → unit test: a path below a folder without search permission asks.
- R10 → unit tests for each name and exception, upper case, a symlink `notes -> .env`; the commands `git show HEAD:.env`, `x --file=.env`, `x < .env` and `cat <CX_HOME>/auth.json` are dangerous, `git commit -m` with a message of 300 bytes is not; `grep` over a project with `.env` shows no line of it and the note.
- R11 → table test with at least 80 lines, among them `/bin/rm -r -f x`, `A=1 rm -rf x`, `$(rm -rf x)`, `echo "$(rm -rf x)"`, `(rm -rf x)`, `{ rm -rf x; }`, `for i in a; do rm -rf $i; done`, `if true; then sudo x; fi`, `git -C d push -f`, `git -c k=v push -fu`, `timeout 5 rm -rf x`, `env A=1 sudo x`, `echo x | xargs rm -rf`, `bash -c 'rm -rf x'`, `curl x | sh`, `git push origin +main`, `git clean -xdf`, `find . -name x -delete`, and an unparsable line with `rm -rf`; `rm -r x`, `git push`, `git clean -n`, `find . -name -delete`, and `echo "rm -rf"` are not dangerous.
- R12 → table test with at least 120 lines, and the test against real shells. Not read-only: `cat .env`, `cat /etc/passwd`, `cat link-to-outside`, `cat ~root/x`, `echo $HOME`, `echo "$(id)"`, `ls *.c`, `ls > x`, `tail -f x`, `grep -r x .`, `grep /etc/passwd -e root`, `file -C`, `wc --files0-from=x`, `echo 'x\' '; touch evil; echo ' 'y\'` with `$SHELL` fish, `ls` with a project folder first in `PATH`, and with the home folder as project `cat .cx/auth.json` and `cat .cx/config.jsonc`. Read-only: `grep 'foo$' a.c`, `cat a.c | head -n 5`, `ls -la src && pwd`.
- R13 → unit tests with real repositories. Not read-only: `core.fsmonitor`, `include.path`, a `promisor` remote, an executable `post-index-change` hook, a submodule whose own settings have `core.fsmonitor`, a linked worktree whose common folder has it, `git diff --output=x`, `git diff --ext-diff`, `git log --format=%GK`, `git log --format=%+G?`, `git branch x`, a link at `lfs`, `lfs/objects`, `lfs/tmp` or `lfs/objects/ab/cd`, `git log --format=mine`, nothing left of `PATH`. Read-only: a fresh `git init`, a clone with a remote, a linked worktree of it, a repository with an executable `pre-commit` hook, one with husky's `core.hooksPath`. With user settings that make git itself start a program of the project (`diff.submodule`, `status.submoduleSummary`, a relative `core.fsmonitor`, `core.hooksPath` or `gpg.program`, a promisor remote) nothing is started. With a filter's program in a project folder that is in `PATH` (absolute, relative, an empty entry, through a link, seen from a linked worktree) it is not started either, while one outside of the project is. For each case called read-only, a program planted through every excluded setting is shown not to run, and `.git/index` is unchanged after `git status` and `git diff` with a file whose time has changed. A project whose `.git` has only a `config`, while the root itself holds `HEAD`, `objects`, `refs` and a `config` with `core.fsmonitor`, is not read-only, and starts nothing even when `.git` loses its files after the check: git stops with "not a git repository".
- R14 → pty test: `p`, then `n`, then `n` denies and stores nothing; `p`, then `y` runs and stores.
- R15 → table test: `zig build test -Dx=y` gives `zig build test …`; `python x.py`, `zig run a.zig`, `timeout 5 zig build`, `eval x`, `/usr/bin/python3 x`, `uv run x`, `npm`, `npm run` and an unknown program give the exact words, as do `bun exec 'x'`, `npm init`, `git config a b`, `zig test a.zig` and `git -C d status`; `a && b`, `x $(y)`, `x > y`, `x *` offer nothing. After approval, `zig build test --foo` matches `zig build test …`; `zig build test && curl x`, `npm exec x` against `npm run build …`, `zig run b.zig` against `zig build …`, and `cat /etc/passwd` against `cat …` do not match.
- R16 → unit and pty tests: after `a` for an edit the next edit runs and an edit of `.git/config` asks; for `/data/x/f` and for the folder `/data/x` the folder `/data/x` is remembered, for reading only; `/data/x/link -> /etc/passwd` then still asks; for `~/f` nothing is offered; a patch with a project file and `/data/x/f`, or with files in two outside folders, offers nothing.
- R17 → unit test: `https://A.com./x` gives `a.com`; `http://a.com:8080` gives `a.com:8080`; neither covers `b.a.com`.
- R18 → unit tests for caps, mode 0600, a broken file and a FIFO; an e2e test in which two processes store at once and both entries remain; a new session in the same project does not ask again, one in another project does.
- R19 → the guard's tests run for `permissions.json`, `permissions.json.<x>.tmp` and `permissions.lock`.
- R20 → pty test: list, remove, and the next call asks again.
- R21 → table tests per tool, with paths outside the project, symlinks in both directions, and limits; the user's `allow python *` covers `python x.py` and not `python x.py; ls`; an "allow" without a pattern does not cover `a && b`; `grep` leaves out a denied file and says so.
- R22 → config tests: a project's "allow" and `permission_mode: "auto"` have no effect and give a warning each; in a project, a broken "deny", a pattern of 1,025 bytes, a 501st rule, `"permissions": 1` and `"permission_mode": 1` do not stop cx from starting, and all but the last make the tools they concern ask; the user's broken rule is an error.
- R23 → e2e: `cx ask` reading `/etc/hosts` exits 2; with `--yes` it runs; `--yes` with `rm -rf x` exits 2 and `x` still exists; with `--mode full-access` it is removed; `--yes` with a patch of `/data/f` and `.env` exits 2; with a project rule `deny git push *`, `--yes` and `echo $(git push` (unparsable) exit 2 in every mode.
- R24 → unit test with two loopback servers: no request reaches the second one; a redirect on the same site is followed. The site comparison treats `http://a.com` to `https://a.com` as the same site and the reverse as a stop.
- R25 → unit test: a file in a mode-000 folder, a symlink loop and a 300-byte name give `AccessDenied`, `SymLinkLoop`, `NameTooLong` without the words "private state"; a walk over an unreadable folder has no note about private state.
- R26 → Linux test with a bind mount (runs where mounting is allowed): the second `read` of a session does not walk `sessions/`, shown by a counter; a session folder removed during the walk does not fail the check.
- R27 → each of the three is removed by hand once and the named test fails; the plan records the output.
- R28 → the test passes 20 of 20 times with two busy loops per CPU.
- R29 → `zig build schema -- --check schema/config.json` passes; a test checks that `/help` and `cx --help` name `/mode`, `/permissions` and `--mode`, that `docs/permissions.md` names every mode, every program of the R12 table and every pattern of R10, and that `docs/ui.md` and `README.md` link to it; in the main spec, a search for "session grant overrides" finds nothing and R22–R24, R31, R41 name this spec.

## Risks

- **The read-only table lets something through.** It is the one place where a command runs unasked because of a list. Only known programs with listed options pass, anything not understood asks, and a test runs the corpus against real shells. `git diff`, `git log -p` and `git show` without a path can print a secret file that is tracked by git; this is accepted and documented.
- **A remembered command does more than the user expects** through later arguments (`git fetch --upload-pack=…`). What is remembered is always shown, general-purpose programs are remembered only word for word, and dangerous calls ask regardless.
- **An allowed build or test runs code that the model has just edited.** There is no sandbox. `auto` therefore asks for builds and tests until the user remembers one, and the documentation says what that means.
- **Dangerous commands can be written so that cx does not see them** (a script file, `eval`, another language). The list guards against accidents; the documentation says so. In `auto` such commands ask anyway, because they are not read-only.
- **A project folder is deleted and another project takes its path.** It inherits the approvals. Accepted; `/permissions` shows them.
- **More questions than before:** reading outside the project and secret files now ask, and `cx ask` scripts that did either need `--yes` or `--mode full-access`. The documentation and the commit message say so.
- **Size:** the part touches `loop.zig` (1,241 lines), `app.zig` (1,361) and `run.zig` (1,429). New logic goes into the files listed under Units; the plan moves code out of `run.zig` first if it would pass 1,500 lines.
