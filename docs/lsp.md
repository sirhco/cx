# Language servers

After `edit`, `write` or `apply_patch` changes a file, cx gives the new text to the file's language server, waits up to 3 s for its diagnostics, and appends the errors to the tool result. The model then sees what it broke in the same step. Warnings and hints are not shown.

## Servers

| Server | Command | Files | Found by, in the project root |
|---|---|---|---|
| `rust-analyzer` | `rust-analyzer` | `.rs` | `Cargo.toml`, `Cargo.lock` |
| `gopls` | `gopls` | `.go` | `go.mod`, `go.work` |
| `typescript-language-server` | `typescript-language-server --stdio` | `.ts` `.tsx` `.mts` `.cts` `.js` `.jsx` `.mjs` `.cjs` | `package.json`, `tsconfig.json`, a lockfile (`package-lock.json`, `pnpm-lock.yaml`, `yarn.lock`, `bun.lockb`, `bun.lock`) |
| `pyright` | `pyright-langserver --stdio` | `.py` `.pyi` | `pyproject.toml` |
| `zls` | `zls` | `.zig` `.zon` | `build.zig` |
| `clangd` | `clangd` | `.c` `.h` `.cc` `.cpp` `.cxx` `.hpp` `.hh` `.hxx` | `compile_commands.json` |

cx installs none of them. A server is used when one of its files is in the project root itself and its command is on your `PATH`.

Only the project root is looked at, never the folders below it, so the list does not depend on the folder you start cx in. A repository whose marker files sit only in member folders, such as `services/api/go.mod` with nothing at the root, gets no diagnostics. Add a server of your own (below) if you need one there.

A command is looked up in your `PATH` without the folders inside the project (and, in a linked git worktree, inside the repository's main folder). A `zls` that the repository brings along in `bin/` is therefore never run.

## Trust

A language server is a program that cx runs by itself, and it reads the project's files and build config, so it starts only once you trust the project, as hooks and MCP servers do ([hooks](hooks.md#the-projects-hooks-and-trust), [MCP servers](mcp.md#trust)). The trust question, "Trust this project's hooks, MCP servers and language servers?", lists each server as `LSP <name>: <path> <arguments>`. A new or removed server, or a changed path or command, asks again. `/hooks` lists them under "language servers (they start on edits):" or "language servers (not trusted: they do not start):".

"Trust" lets the servers start from the next edit. "Don't trust", in `/hooks` or `/mcp`, stops them at once. Servers stop in parallel, so stopping them all takes about 1.5 s at most. On a terminal narrower than 61 columns the question's title is cut, not wrapped.

`cx ask` starts them when the stored answer is "Trust", or with `--trust-project`, which stores nothing; otherwise it counts them in its warning, such as `cx: warning: 1 language server skipped: this project is not trusted; answer the question in cx, or pass --trust-project`. `cx acp` starts them only with a stored "Trust". Subagents use the answer of the cx that runs them.

In a project that is not trusted, the first edit of a file that a server would take says once: `language server <name> not started: this project is not trusted; answer the trust question in cx (/hooks), or pass --trust-project to cx ask`.

## Config

The `lsp` key, in `~/.cx/config.jsonc` (or `CX_CONFIG_CONTENT`):

```jsonc
{
  "lsp": {
    // a built-in server: change its command or files, or turn it off
    "zls": { "command": ["/opt/zls/bin/zls"] },
    "clangd": { "disabled": true },
    // a server of your own needs command and extensions
    "my-ls": { "command": ["my-ls", "--stdio"], "extensions": [".my"] }
  }
}
```

- `"lsp": false` turns every server off; `true`, or no `lsp` key, uses the built-in ones.
- An entry has `disabled` (true or false), `command` (1 to 64 strings; the first is a program name without `/`, or an absolute path) and `extensions` (1 to 32, each `.` and 1 to 15 letters, digits, `_`, `+` or `-`). A later file replaces each field it sets, a list as a whole; `"disabled": false` turns a server back on.
- Names are 1 to 32 of `a-z`, `0-9` and `-`, not starting with `-`. At most 32 servers in all, the built-in ones included.
- An invalid entry, or a server of your own without `command` or `extensions`, is a config error that names the file and the server.
- A file goes to the first server, in the table's order and then yours, whose `extensions` hold its extension (case-sensitive).

A project's config (`cx.jsonc`, `.cx/config.jsonc`) can only turn servers off: `"lsp": false` or `"lsp": { "<name>": { "disabled": true } }`. Everything else a project says under `lsp` is ignored, with a warning such as `lsp.zls in /p/cx.jsonc is ignored: a project can only turn a language server off`.

## What the model sees

After `edit` or `write`, when the file has errors:

```
wrote 120 bytes to src/main.zig

LSP errors detected in this file, please fix:
<diagnostics file="src/main.zig">
ERROR [12:5] use of undeclared identifier 'foo'
</diagnostics>
```

After `apply_patch`, each written file with errors gets `LSP errors detected in <path>, please fix:` and its block, in patch order. Then, when other files of the same servers have errors, `LSP errors detected in other files:` and their blocks, most recently reported first.

- Lines are `ERROR [<line>:<column>] <message>`, from 1, sorted; at most 20 per file, then `... and N more`. A message is cut at 500 bytes.
- At most 6 blocks per result, at most 5 of them for other files.
- A file without errors, or whose server sent nothing in time, adds nothing.
- Esc, or the turn's cancel, ends the wait at once; the file stays written.

## How a server runs

- In its own process group, with your environment and `AI_AGENT=cx`; its stderr goes to `/dev/null`.
- In its root: the nearest folder, from the edited file's folder up to the project root, with a workspace file (`Cargo.lock`, `go.work`, a lockfile, `build.zig`, `compile_commands.json`), else with another of its files, else the project root. A Cargo workspace or a monorepo with a lockfile at its top gets one server. A subagent in a git worktree gets servers rooted in its worktree. A file outside the project gets no diagnostics.
- It starts on the first edit of one of its files, and has 3 s from the edit, its start included. One that is not ready by then keeps starting and is used from the next edit.
- cx sends each file's whole text. A server keeps at most 256 open files; the one edited least recently is closed first.
- At most 4 servers run per cx; a fifth stops the one edited least recently.
- When cx ends, each server gets `shutdown` and waits up to 500 ms for the reply, then gets `exit` and up to 500 ms more to end, then its group is killed.

## Failures

A server that cannot be run, does not answer within 30 s, answers its start with an error, exits, or sends output cx cannot read, is stopped, and one warning names it:

- `language server <name> could not start: <reason>; edits go on without its diagnostics until cx restarts`
- `language server <name> stopped: <reason>; edits go on without its diagnostics until cx restarts`
- `language server <name> sent output cx cannot read: <what>; edits go on without its diagnostics until cx restarts`

A server that does not read what cx sends is stopped when the 3 s pass. Edits always succeed; only the diagnostics are missing. A file whose text is not UTF-8, or whose message would be over 16 MiB, gets no diagnostics.

Language servers do not learn about files that `shell` changes.
