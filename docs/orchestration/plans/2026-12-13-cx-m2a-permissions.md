# cx M2a: Permissions and Modes Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use orchestration:sdd (recommended), orchestration:sdd-slim (mechanical low-risk work), or orchestration:exec-plan (separate session) to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** The user decides once instead of every time: permission modes, rules and remembered approvals, without giving a repository any way to remove a question.

**Architecture:**
- `src/permissions` is pure: it parses command lines, judges them, matches rules and approvals, and decides. Only `store.zig` in it does I/O. It depends on `shared` only.
- `src/tools/targets.zig` collects the facts about a call (real paths, secret files, git's settings). `src/agent/gate.zig` passes them to `permissions.decide`, asks the user, and stores an approval. `src/agent/loop.zig` only calls the gate.
- One `permissions.State` in `Runtime` holds the mode, rules and approvals. The UI changes it under its mutex while a turn runs.

**Tech Stack:** Zig 0.17.1 std only, go-task v3, the repository's pty harness for end-to-end tests.

**Spec:** `docs/orchestration/specs/2026-12-13-cx-m2a-permissions-design.md`

**Base:** `main` with the branch `ci-fixes` merged. That branch delivers R28 (`src/gateway/stream.zig`), so no task here does. Before Task 1, in the worktree, run `git merge main` and then `task ci` (expected: exit 0).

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

## Spec Coverage

| Requirement | Task(s) |
|---|---|
| R1 the table of modes | 3, 8, 9 |
| R2 git's and cx's own settings | 3, 8, 11 |
| R3 the mode at the start | 5, 9, 10 |
| R4 Shift-Tab, `/mode` | 10 |
| R5 footer, change during a turn | 9, 10 |
| R6, R7 the decision | 3 |
| R8 texts of denied results | 9 |
| R9 a path that cannot be resolved | 8 |
| R10 secret files | 2, 8 |
| R11 dangerous commands | 1, 2 |
| R12 read-only commands | 1, 2, 8 |
| R13 git | 2, 8 |
| R14 the two-step prompt | 9, 11 |
| R15, R16, R17 what is remembered | 3, 7, 8, 11 |
| R18 approvals of a session and a project | 4, 9, 11 |
| R19 `permissions.json` is private | 6 |
| R20 `/permissions` | 4, 10, 11 |
| R21 rules, walks | 3, 8 |
| R22 rules in config files | 5 |
| R23 `cx ask` | 9 |
| R24 redirects | 7 |
| R25, R26, R27 private files | 6 |
| R28 no test that fails on a slow machine | branch `ci-fixes` |
| R29 documentation | 5, 10, 12 |

**Order:** 1 command lines · 2 dangerous and read-only · 3 patterns, decision, offers · 4 store and state · 5 config · 6 private files · 7 redirects · 8 facts about a call · 9 gate, loop, `cx ask` · 10 modes in the UI · 11 two-step prompt · 12 documentation

## How to Read the Steps

- The code has been compiled and tested in this order, and every block is complete. Type nothing from memory.
- "Create `X` with its tests" followed later by "Put this at the top of `X`" makes one file: the code, an empty line, the tests.
- A `diff` block is a patch against the tree at that moment. Save it to a file outside the repository and run `git apply --recount <file>`. If it does not apply, make the same change by hand; do not skip a hunk.
- Files in `tests/fuzz/corpus/` are binary; the given command writes them.
- Tests need `git` and `/bin/sh`. Tests that bind-mount (Linux) skip where mounting is not allowed.
- Never run the tests with the real `~/.cx`, and never run `task smoke`.

---

### Task 1: Command lines as simple commands

**Implements:** R11 and R12 (finding every command of a line, and the lines cx understands completely)

**Files:**
- Move: `src/tools/search/wildmatch.zig` → `src/shared/wildmatch.zig`
- Create: `src/permissions/command.zig`, `src/permissions/command_lex.zig`, `src/permissions/command_scan.zig`
- Modify: `THIRD_PARTY_NOTICES.md`, `src/permissions/permissions.zig`, `src/shared/shared.zig`, `src/tools/search/ignore.zig`, `src/tools/search_tools.zig`, `src/tools/tools.zig`
- Test: `src/permissions/command.zig` (also for `command_scan.zig`), `src/permissions/command_lex.zig`

**Interfaces:**
- Consumes: `../fx/src/core/shell_command/command_lex.zig` (Apache-2.0), `std`.
- Produces:
  - `shared.wildmatch` (moved from `src/tools/search/`, unchanged)
  - `src/permissions/command.zig`: `pub const Redirect = struct`; `pub const Simple = struct`; `pub const Line = struct`; `pub fn all(arena: std.mem.Allocator, text: []const u8) std.mem.Allocator.Error!Line`; `pub fn plain(arena: std.mem.Allocator, text: []const u8, home: ?[]const u8) std.mem.Allocator.Error!?[]const Simple`; `pub const Behind = union(enum)`; `pub fn behind(arena: std.mem.Allocator, words: []const []const u8) !Behind`; `pub fn isShell(program: []const u8) bool`; `pub fn baseName(word: []const u8) []const u8`; `pub fn isOneOf(list: []const []const u8, word: []const u8) bool`; `pub const max_depth = 4;`; `pub const max_commands = 4096;`; `pub const max_plain_bytes = 8192;`
  - `src/permissions/command_scan.zig`: `pub fn parts(arena: std.mem.Allocator, text: []const u8) std.mem.Allocator.Error!?Parts`; `pub const Parts = struct`
  - `src/permissions/command_lex.zig`: `pub fn tokenize_argv(alloc: std.mem.Allocator, command: []const u8) !Argv`; `pub fn pipe_segments(alloc: std.mem.Allocator, command: []const u8) ![]PipeSegment`; `pub fn redirection_kind(value: []const u8) ?RedirectionKind`; `pub fn isControlOperator(value: []const u8) bool`; `pub fn quoteWord(alloc: std.mem.Allocator, word: []const u8) std.mem.Allocator.Error![]u8`

**Know this first:**
- `all` never fails on a strange line. It sets `parsed = false` and splits the line at blanks, quotes and shell characters, so that a dangerous command in it is still found. `plain` is the opposite: null for everything that cx does not understand completely. Only `plain` may lead to a command that runs unasked.
- `command_scan.parts` runs first. It removes comments and the text of here-documents, and takes out every substitution with quotes counted as a shell counts them, anew in each. Without it an apostrophe in a comment would hide the commands on the next lines. What shells read differently is `null`, and then `all` guesses.
- A variable in the place of the program may be empty, so `behind` drops it: `$x rm -rf y` runs `rm`.
- `Line.every` also has the commands behind `env`, `timeout`, `bash -c` and so on, down to `max_depth`. One `Reader` does all of it, so that its limits hold for the whole line. A guess is not followed: what is behind it is a guess already, and following each would multiply.
- `Line.cut` says that a limit was met. Then the line is not `parsed`, and Task 2 calls it dangerous.
- `all` takes an arena: it frees nothing.

- [ ] **Step 1: Write the failing tests.**

Run:

```bash
git mv src/tools/search/wildmatch.zig src/shared/wildmatch.zig
```

Create `src/permissions/command.zig` with its tests:

```zig
test "simple commands of a line" {
    var s = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer s.deinit();
    const a = s.allocator();
    for ([_][2][]const u8{
        .{ "ls -la src && pwd", "ls,-la,src;pwd;" },
        .{ "cat a | head -n 5", "cat,a;|head,-n,5;" },
        .{ "A=1 B=2 rm -rf x", "rm,-rf,x;" },
        .{ "x 2>&1 >out <in", "x>&1>out<in;" },
        .{ "(rm -rf x)", "rm,-rf,x;" },
        .{ "{ rm -rf x; }", "rm,-rf,x;" },
        .{ "for i in a; do rm -rf $i; done", "for,i,in,a;rm,-rf,$i;" },
        .{ "if true; then sudo x; fi", "true;sudo,x;" },
        .{ "a\nb", "a;b;" },
        .{ "a \\\nb", "a,b;" },
        .{ "echo \"$(rm -rf x)\"", "echo,$-;rm,-rf,x;" },
        .{ "echo '$(rm -rf x)'", "echo,$(rm -rf x);" },
        .{ "echo `sudo x`", "echo,$-;sudo,x;" },
        .{ "curl x | sh", "curl,x;|sh;" },
        .{ "curl x | (sh)", "curl,x;|sh;" },
        .{ "echo \"a", "echo,a;a;?" },
        .{ "a # don't\nrm -rf x\n# it's", "a;rm,-rf,x;" },
        .{ "a b#c '#' \\#d ${e#f}", "a,b#c,#,#d,$-;" },
        .{ "cat <<'E' | x\ndon't $(a)\nE\nrm y", "cat<<E;|x;rm,y;" },
        .{ "cat <<-E; b\n\tit's $(a)\n\tE\nrm y", "cat<<E;b;rm,y;a;" },
        .{ "cat <<A <<\"B\"\n'\nA\n\"\nB\nz", "cat<<A<<B;z;" },
        .{ "sh <<E\nrm x\nE", "sh<<E;rm,x;" },
        .{ "env bash -s <<< 'rm x'", "env,bash,-s<<<rm x;rm,x;" },
        .{ "echo \"$(date): it's $(a)\"", "echo,$-: it's $-;date;a;" },
        .{ "echo \"$(echo \"it's\")\"; rm x; echo \"it's\"", "echo,$-;rm,x;echo,it's;echo,it's;" },
        .{ "echo `a \\`b\\``", "echo,$-;a,$-;b;" },
        .{ "echo \"$(case x in a) rm y;; esac)\"", "echo,$-;case,x,in,a;rm,y;" },
        .{ "a |\nb", "a;|b;" },
        .{ "a |& b", "a;|b;" },
        .{ "a | (b && c) ; d", "a;|b;|c;d;" },
        .{ "a | while b; do c; done; d", "a;|b;|c;d;" },
        .{ "a $((1<<2)) b", "a,$-,b;<<2;" },
        .{ "a $'b c'", "a,b c;" },
        .{ "rm ${d} -rf \"${e:-x y}\"", "rm,$d,-rf,$-x y;" },
        .{ "a $'it\\'s' b", "a,it,s,b;it,s,b;s,b;b;?" },
        .{ "cat <<E\nit's\n", "cat,<<E,it,s;<<E,it,s;it,s;s;?" },
        .{ "echo ';' \\; x", "echo,;,;,x;" },
    }) |c| try std.testing.expectEqualStrings(c[1], try show(a, c[0]));
}

test "plain lines" {
    var s = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer s.deinit();
    const a = s.allocator();
    for ([_][]const u8{ "ls -la src && pwd", "grep 'foo$' a.c", "cat a | head -n 5", "x 2>&1", "x 2>/dev/null; y", "cat ~/x", "cat \\$x", "git show HEAD~1", "a --b=c" }) |t| {
        if (try plain(a, t, "/h") == null) {
            std.debug.print("not plain: {s}\n", .{t});
            return error.TestFailed;
        }
    }
    for ([_][]const u8{ "", "a &", "a || b", "a |& b", "(a)", "{ a; }", "a $x", "a \"$x\"", "a `b`", "a > x", "a 2>x", "a 1>&2", "a >&2", "a *.c", "a ?", "a [b]", "a {b,c}", "A=1 b", "a ~root", "a =ls", "a #b", "a\nb", "a \\\nb", "if a; then b; fi", "! a", "time a", "a ;; b", "a; ", "a 'b", "a <x", "[[ a ]]", "a\rb" }) |t| {
        if (try plain(a, t, "/h") != null) {
            std.debug.print("plain: {s}\n", .{t});
            return error.TestFailed;
        }
    }
    try std.testing.expectEqualStrings("/h/x", (try plain(a, "cat ~/x", "/h")).?[0].words[1]);
    try std.testing.expectEqualStrings("~/x", (try plain(a, "cat '~/x'", "/h")).?[0].words[1]);
}
```

Patch `src/permissions/permissions.zig`:

```diff
--- a/src/permissions/permissions.zig
+++ b/src/permissions/permissions.zig
@@ -1,5 +1,6 @@
 //! Permissions front door. M1 has only the built-in default; rulesets arrive in M2.
 const std = @import("std");
+pub const command = @import("command.zig");
 
 pub const Effect = enum { read, write, exec, net, meta };
 pub const Decision = enum { allow, ask, deny };
```

Patch `src/shared/shared.zig`:

```diff
--- a/src/shared/shared.zig
+++ b/src/shared/shared.zig
@@ -22,4 +23,5 @@ test {
     _ = @import("process.zig");
     _ = @import("sanitize.zig");
     _ = @import("regular_file.zig");
+    _ = @import("wildmatch.zig");
 }
```

Patch `src/tools/tools.zig`:

```diff
--- a/src/tools/tools.zig
+++ b/src/tools/tools.zig
@@ -180,7 +180,6 @@ test {
     _ = @import("html_md.zig");
     _ = @import("search_tools.zig");
     _ = @import("search/regex.zig");
-    _ = @import("search/wildmatch.zig");
     _ = @import("search/ignore.zig");
     _ = @import("search/walk.zig");
     _ = @import("search/search_fuzz.zig");
```

- [ ] **Step 2: Run them to see them fail.**

Run: `task test`
Expected: FAIL to compile, among others with `src/permissions/command.zig: error: use of undeclared identifier 'std'` and `unable to load "wildmatch.zig": FileNotFound`.

- [ ] **Step 3: Write the code.**

Patch `THIRD_PARTY_NOTICES.md`:

```diff
--- a/THIRD_PARTY_NOTICES.md
+++ b/THIRD_PARTY_NOTICES.md
@@ -16,9 +16,10 @@ Each ported file starts with `// Ported from vercel-labs/fx <path> (Apache-2.0).
 | `tests/fixtures/openai_responses/text.sse` | `tests/e2e/fixtures/custom-endpoint-captures/responses-text.sse` (unchanged) |
 | `tests/fixtures/openai_responses/tool_call.sse` | `tests/e2e/fixtures/custom-endpoint-captures/responses-tool-call.sse` (unchanged) |
 | `src/tools/search/regex.zig` | `src/core/regex/regex.zig` (adds `matchesBounded` with a work budget, charging epsilon-closure visits, and a cancel flag; `matches` swaps its state lists by pointer) |
-| `src/tools/search/wildmatch.zig` | `src/core/indexer/wildmatch.zig` (the `debug_trace` log on budget exhaustion dropped; adds `matchCounted` work metering) |
+| `src/shared/wildmatch.zig` | `src/core/indexer/wildmatch.zig` (the `debug_trace` log on budget exhaustion dropped; adds `matchCounted` work metering) |
 | `src/tools/search/ignore.zig` | `src/core/indexer/ignore.zig` (adds `decideCounted` work metering, a sorted plain-name lookup and a suffix shortcut) |
 | `src/tools/search/search_fuzz.zig` | `regex_compile` target from `src/core/regex/regex_fuzz.zig` (adapted as `regex_compile_match`; adds `gitignore_parse`) |
 | `src/ui/width_data.zig` | `src/core/shared/unicode_display_data.zig` (wide and emoji-presentation ranges merged; emoji sequences dropped; `zero` and `pictographic` are cx-only) |
 | `src/ui/block_parse.zig` | `src/core/agent/presentation/block_parse.zig` (footnotes, definitions, setext headings and indented code dropped; one list parser; helpers from `text_util.zig` replaced) |
 | `src/ui/highlight.zig` | keyword lists from `src/core/agent/presentation/code_highlight_languages.zig` (some words added; the tokenizer is cx-only) |
+| `src/permissions/command_lex.zig` | `src/core/shell_command/command_lex.zig` |
```

Put this at the top of `src/permissions/command.zig`, above the tests:

```zig
//! A shell command line as the simple commands in it. Nothing is run or expanded.
const std = @import("std");
const lex = @import("command_lex.zig");
const scan = @import("command_scan.zig");

pub const max_depth = 4;
/// Also the most that may be behind them.
pub const max_commands = 4096;
/// Most words of a guessed command.
const max_guessed_words = 64;

pub const Redirect = struct {
    /// The number right before the operator; empty without one.
    fd: []const u8 = "",
    op: []const u8,
    target: []const u8,
};

pub const Simple = struct {
    /// Without quotes, assignments, reserved words and redirections.
    words: []const []const u8,
    assignments: []const []const u8 = &.{},
    redirects: []const Redirect = &.{},
    /// It reads the pipe of the command before it.
    piped: bool = false,
    /// A guess, see `Line`. The words after the first are the first ones of other guesses.
    guessed: bool = false,
};

pub const Line = struct {
    /// Those written in the line itself.
    commands: []const Simple,
    /// The same, and what is behind wrappers such as `env` and in the text given to a shell.
    every: []const Simple,
    /// False: some of it could not be parsed, and commands from there are guesses.
    parsed: bool,
    /// There was more than `max_commands` or `max_bytes`, which is missing here.
    cut: bool,
};

/// All text that is read for one line, counted again for every time it is read.
const max_bytes = 1 << 20;

const opening = [_][]const u8{ "if", "then", "else", "elif", "do", "while", "until", "!", "coproc" };
const closing = [_][]const u8{ "fi", "done", "esac" };
const compound = [_][]const u8{ "if", "while", "until", "for", "case", "select" };

pub fn isOneOf(list: []const []const u8, word: []const u8) bool {
    for (list) |x| if (std.mem.eql(u8, x, word)) return true;
    return false;
}

/// Every simple command of `text`, also in substitutions, groups, and here-documents that a
/// shell runs.
pub fn all(arena: std.mem.Allocator, text: []const u8) std.mem.Allocator.Error!Line {
    var r: Reader = .{ .arena = arena };
    try r.read(text, 0, false, false);
    const commands = try arena.dupe(Simple, r.out.items);
    r.out.clearRetainingCapacity();
    for (commands) |c| try r.follow(c, 0);
    return .{ .commands = commands, .every = r.out.items, .parsed = r.parsed and !r.cut, .cut = r.cut };
}

/// One for a whole line, so that the limits hold however deep commands are in each other.
const Reader = struct {
    arena: std.mem.Allocator,
    out: std.ArrayList(Simple) = .empty,
    added: usize = 0,
    bytes: usize = 0,
    parsed: bool = true,
    cut: bool = false,

    const Error = std.mem.Allocator.Error;

    fn add(r: *Reader, c: Simple) Error!void {
        if (r.added == 2 * max_commands) {
            r.cut = true;
            return;
        }
        r.added += 1;
        try r.out.append(r.arena, c);
    }

    /// Adds the commands of `text`. `piped`: it runs where a pipe is read. `documents`: what
    /// it prints is run, so its here-documents count.
    fn read(r: *Reader, text: []const u8, depth: usize, piped: bool, documents: bool) Error!void {
        r.bytes += text.len;
        if (r.bytes > max_bytes) {
            r.cut = true;
            return;
        }
        if (depth <= max_depth) if (try scan.parts(r.arena, text)) |p| {
            if (lex.tokenize_argv(r.arena, p.text)) |argv| {
                var list: std.ArrayList(Simple) = .empty;
                if (try split(r.arena, &list, argv.tokens, p.text)) {
                    var input = documents;
                    var output = documents;
                    for (list.items) |c_| {
                        var c = c_;
                        c.piped = c.piped or piped;
                        try r.add(c);
                        const runs = try runsWhat(r.arena, c.words);
                        input = input or runs.input;
                        output = output or runs.output;
                        if (runs.input) for (c.redirects) |x| if (std.mem.eql(u8, x.op, "<<<")) {
                            if (std.mem.indexOfScalar(u8, x.target, '$') != null) output = true;
                            try r.read(x.target, depth + 1, false, false);
                        };
                    }
                    // Which of them belongs to the shell is not looked at: `(bash) <<E`.
                    if (input) for (p.documents) |d| try r.read(d, depth + 1, false, false);
                    for (p.substitutions) |b| try r.read(b, depth + 1, false, output);
                    return;
                }
            } else |e| if (e == error.OutOfMemory) return error.OutOfMemory;
        };
        r.parsed = false;
        // For a line that cannot be parsed: a command may start at each piece. `\rm` is `rm`.
        const bare = try std.mem.replaceOwned(u8, r.arena, try std.mem.replaceOwned(u8, r.arena, text, "\\", ""), ":-", " ");
        var pieces: std.ArrayList([]const u8) = .empty;
        var it = std.mem.tokenizeAny(u8, bare, between);
        while (it.next()) |p| try pieces.append(r.arena, p);
        const pipe = if (std.mem.indexOfScalar(u8, bare, '|')) |at| @intFromPtr(bare.ptr) + at else std.math.maxInt(usize);
        for (pieces.items, 0..) |p, i| {
            if (r.cut) return;
            try r.add(.{ .words = window(pieces.items[i..]), .piped = piped or @intFromPtr(p.ptr) > pipe, .guessed = true });
        }
    }

    /// Adds `c` and what is behind it.
    fn follow(r: *Reader, c: Simple, depth: usize) Error!void {
        try r.add(c);
        // What is behind a guess is another guess.
        if (c.guessed or r.cut) return;
        if (depth == max_depth) {
            // Too deep to follow: any word may be the program.
            for (1..@max(1, c.words.len)) |i| {
                if (r.cut) return;
                try r.add(.{ .words = window(c.words[i..]), .piped = c.piped, .guessed = true });
            }
            return;
        }
        switch (try behind(r.arena, c.words)) {
            .none => {},
            .words => |w| try r.follow(.{ .words = w, .piped = c.piped }, depth + 1),
            .text => |t| {
                const before = r.out.items.len;
                try r.read(t, depth + 1, c.piped, false);
                const found = try r.arena.dupe(Simple, r.out.items[before..]);
                r.out.shrinkRetainingCapacity(before);
                for (found) |x| try r.follow(x, depth + 1);
            },
        }
    }
};

const between = " \t\r\n\x00'\"(){};&|$`";

fn window(words: []const []const u8) []const []const u8 {
    return words[0..@min(max_guessed_words, words.len)];
}

/// `input`: a shell runs what it reads. `output`: one runs what a substitution printed.
fn runsWhat(arena: std.mem.Allocator, words_: []const []const u8) std.mem.Allocator.Error!struct { input: bool = false, output: bool = false } {
    var words = words_;
    for (0..max_depth) |_| switch (try behind(arena, words)) {
        .words => |w| words = w,
        .text => |t| {
            var it = std.mem.tokenizeAny(u8, t, between);
            const shell = while (it.next()) |p| {
                if (isShell(baseName(p))) break true;
            } else false;
            return .{ .input = shell, .output = std.mem.indexOfScalar(u8, t, '$') != null };
        },
        .none => break,
    };
    return .{ .input = words.len > 0 and isShell(baseName(words[0])) and shellArgs(words[1..]).reads_input };
}

/// What a command is in, and whether that reads a pipe.
const Group = struct { kind: enum { parens, braces, compound }, piped: bool };

fn split(arena: std.mem.Allocator, out: *std.ArrayList(Simple), tokens: []const lex.ArgvToken, text: []const u8) !bool {
    var words: std.ArrayList([]const u8) = .empty;
    var sets: std.ArrayList([]const u8) = .empty;
    var redirects: std.ArrayList(Redirect) = .empty;
    var groups: std.ArrayList(Group) = .empty;
    var piped = false;
    var ok = true;
    var i: usize = 0;
    while (i <= tokens.len) : (i += 1) {
        const t = if (i < tokens.len) tokens[i] else null;
        const op: ?[]const u8 = if (t) |x| (if (!x.quoted and lex.isControlOperator(x.value) and isOperator(x.raw)) x.value else null) else null;
        if (t == null or op != null or lineBreakBefore(tokens, i, text)) {
            const around = groups.items.len > 0 and groups.items[groups.items.len - 1].piped;
            const some = words.items.len > 0 or redirects.items.len > 0 or sets.items.len > 0;
            if (some) {
                try out.append(arena, .{ .words = try words.toOwnedSlice(arena), .assignments = try sets.toOwnedSlice(arena), .redirects = try redirects.toOwnedSlice(arena), .piped = piped or around });
            }
            words = .empty;
            sets = .empty;
            redirects = .empty;
            if (t == null) break;
            if (op) |o| {
                if (std.mem.eql(u8, o, "(") or std.mem.eql(u8, o, "{")) {
                    // `x | (sh)` and `x | { sh; }`: all in the group reads the pipe.
                    try groups.append(arena, .{ .kind = if (o[0] == '(') .parens else .braces, .piped = piped or around });
                } else if (std.mem.eql(u8, o, ")") or std.mem.eql(u8, o, "}")) {
                    // Not the `)` of a pattern of `case`.
                    const kind: @FieldType(Group, "kind") = if (o[0] == ')') .parens else .braces;
                    if (groups.items.len > 0 and groups.items[groups.items.len - 1].kind == kind) _ = groups.pop();
                }
                // `|&` may be two tokens.
                const both = std.mem.eql(u8, o, "&") and i > 0 and std.mem.eql(u8, tokens[i - 1].raw, "|") and tokens[i - 1].end == t.?.start;
                piped = std.mem.eql(u8, o, "|") or std.mem.eql(u8, o, "|&") or both;
                continue;
            }
            // A line may break after `|`.
            if (some) piped = false;
        }
        const tok = t.?;
        if (!tok.quoted and lex.redirection_kind(tok.value) != null and tok.raw[0] != '\\') {
            // `2>`: the number belongs to the operator.
            const fd = if (words.items.len > 0 and tokens[i - 1].end == tok.start and isNumber(tokens[i - 1].raw)) words.pop().? else "";
            if (i + 1 < tokens.len and !lex.isControlOperator(tokens[i + 1].value)) {
                try redirects.append(arena, .{ .fd = fd, .op = tok.value, .target = tokens[i + 1].value });
                i += 1;
            } else ok = false;
            continue;
        }
        if (words.items.len == 0) {
            if (!tok.quoted and isOneOf(&compound, tok.value)) {
                const around = groups.items.len > 0 and groups.items[groups.items.len - 1].piped;
                try groups.append(arena, .{ .kind = .compound, .piped = piped or around });
            }
            if (!tok.quoted and isOneOf(&closing, tok.value)) {
                if (groups.items.len > 0 and groups.items[groups.items.len - 1].kind == .compound) _ = groups.pop();
                continue;
            }
            if (!tok.quoted and isOneOf(&opening, tok.value)) continue;
            if (isAssignment(tok.raw)) {
                try sets.append(arena, tok.value);
                continue;
            }
        }
        try words.append(arena, tok.value);
    }
    return ok;
}

fn isOperator(raw: []const u8) bool {
    return std.mem.indexOfScalar(u8, ";&|(){}", raw[0]) != null;
}

fn isNumber(raw: []const u8) bool {
    for (raw) |c| if (!std.ascii.isDigit(c)) return false;
    return raw.len > 0;
}

fn lineBreakBefore(tokens: []const lex.ArgvToken, i: usize, text: []const u8) bool {
    if (i == 0 or i >= tokens.len) return false;
    var at = tokens[i - 1].end;
    while (at < tokens[i].start) : (at += 1) {
        if (text[at] == '\\' and at + 1 < text.len and text[at + 1] == '\n') {
            at += 1;
        } else if (text[at] == '\n') return true;
    }
    return false;
}

pub fn isAssignment(raw: []const u8) bool {
    const eq = std.mem.indexOfScalar(u8, raw, '=') orelse return false;
    const name = raw[0..if (eq > 0 and raw[eq - 1] == '+') eq - 1 else eq];
    if (name.len == 0 or std.ascii.isDigit(name[0])) return false;
    for (name) |c| if (!std.ascii.isAlphanumeric(c) and c != '_') return false;
    return true;
}

const shells = [_][]const u8{ "sh", "bash", "zsh", "dash", "fish", "ksh" };

pub fn isShell(program: []const u8) bool {
    return isOneOf(&shells, program);
}

pub fn baseName(word: []const u8) []const u8 {
    return if (std.mem.lastIndexOfScalar(u8, word, '/')) |i| word[i + 1 ..] else word;
}

pub const Behind = union(enum) {
    none,
    /// The words of the command that a wrapper starts.
    words: []const []const u8,
    /// Text that a shell runs.
    text: []const u8,
};

pub const ShellArgs = struct {
    /// What `-c` runs.
    text: ?[]const u8 = null,
    /// It runs what it reads from its input.
    reads_input: bool = false,
};

pub fn shellArgs(args: []const []const u8) ShellArgs {
    var runs_text = false;
    var reads = false;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (a.len > 0 and (a[0] == '-' or a[0] == '+')) {
            if (std.mem.startsWith(u8, a, "--command=")) return .{ .text = a["--command=".len..] };
            if (std.mem.eql(u8, a, "-") or std.mem.eql(u8, a, "--")) {
                i += 1;
                if (i == args.len) break;
            } else if (std.mem.startsWith(u8, a, "--")) {
                if (std.mem.eql(u8, a, "--command")) runs_text = true;
                if (isOneOf(&.{ "--rcfile", "--init-file" }, a)) i += 1;
                continue;
            } else {
                for (a[1..]) |c| switch (c) {
                    'c' => runs_text = runs_text or a[0] == '-',
                    's' => reads = reads or a[0] == '-',
                    // Their value is a word of its own.
                    'o', 'O' => i += 1,
                    else => {},
                };
                continue;
            }
        }
        if (runs_text) return .{ .text = args[i] };
        // A script, but `/dev/stdin` and the like are the input.
        return .{ .reads_input = reads or std.mem.startsWith(u8, args[i], "/dev/") };
    }
    return .{ .reads_input = !runs_text };
}

/// What a wrapper such as `env`, or a shell with `-c`, starts.
pub fn behind(arena: std.mem.Allocator, words: []const []const u8) !Behind {
    if (words.len == 0) return .none;
    // What `$x` and `$(x)` stand for may be nothing, and then the rest is the command.
    if (std.mem.indexOfScalar(u8, words[0], '$') != null) {
        const rest = try withoutExpansions(arena, words[0]);
        if (rest.len == 0) {
            for (words[1..], 1..) |w, i| if ((try withoutExpansions(arena, w)).len > 0) return .{ .words = words[i..] };
            return .none;
        }
        if (rest.len < words[0].len) return .{ .words = try std.mem.concat(arena, []const u8, &.{ &.{rest}, words[1..] }) };
    }
    if (words.len < 2) return .none;
    const p = baseName(words[0]);
    if (isShell(p)) return if (shellArgs(words[1..]).text) |t| .{ .text = t } else .none;
    if (std.mem.eql(u8, p, "eval")) return .{ .text = try std.mem.join(arena, " ", words[1..]) };
    const w = for (wrappers) |w| {
        if (std.mem.eql(u8, w.name, p)) break w;
    } else return .none;
    var i: usize = 1;
    while (i < words.len) : (i += 1) {
        const a = words[i];
        if (std.mem.eql(u8, a, "--")) {
            i += 1;
            break;
        }
        if (std.mem.startsWith(u8, a, "--")) {
            const eq = std.mem.indexOfScalar(u8, a, '=');
            const name = a[0 .. eq orelse a.len];
            // Programs take any beginning of an option that is clear.
            if (w.text != 0 and std.mem.startsWith(u8, "--split-string", name) and name.len > 3)
                return textAnd(arena, if (eq) |e| a[e + 1 ..] else "", words[i + 1 ..]);
            if (eq == null) for (w.long) |l| if (std.mem.startsWith(u8, l, name)) {
                i += 1;
                break;
            };
            continue;
        }
        if (a.len > 1 and a[0] == '-') {
            for (a[1..], 1..) |c, k| {
                if (std.mem.indexOfScalar(u8, w.prints, c) != null) return .none;
                if (w.text != 0 and c == w.text) return textAnd(arena, a[k + 1 ..], words[i + 1 ..]);
                if (std.mem.indexOfScalar(u8, w.short, c) == null) continue;
                // `-n 5`, not `-n5`: the value is a word of its own.
                if (k + 1 == a.len) i += 1;
                break;
            }
            continue;
        }
        break;
    }
    if (std.mem.eql(u8, p, "timeout")) i += 1;
    // `env A=1 x`, `time while x; do …`
    while (i < words.len and (isOneOf(&opening, words[i]) or isAssignment(words[i]))) i += 1;
    return if (i < words.len) .{ .words = words[i..] } else .none;
}

fn withoutExpansions(arena: std.mem.Allocator, word: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < word.len) {
        if (word[i] != '$' or i + 1 == word.len) {
            try out.append(arena, word[i]);
            i += 1;
            continue;
        }
        i += 1;
        const named = std.ascii.isAlphabetic(word[i]) or word[i] == '_';
        i += 1;
        while (named and i < word.len and (std.ascii.isAlphanumeric(word[i]) or word[i] == '_')) i += 1;
    }
    return out.items;
}

/// `env -S 'x y' z` starts `x y z`.
fn textAnd(arena: std.mem.Allocator, text: []const u8, rest: []const []const u8) !Behind {
    return .{ .text = try std.mem.join(arena, " ", &.{ text, try std.mem.join(arena, " ", rest) }) };
}

const Wrapper = struct {
    name: []const u8,
    /// The options that take the next word.
    short: []const u8 = "",
    long: []const []const u8 = &.{},
    /// The option whose value is split into words.
    text: u8 = 0,
    /// With one of these it starts nothing.
    prints: []const u8 = "",
};

const wrappers = [_]Wrapper{
    .{ .name = "env", .short = "uCP", .long = &.{ "--unset", "--chdir" }, .text = 'S' },
    .{ .name = "command", .prints = "vV" },
    .{ .name = "exec", .short = "a" },
    .{ .name = "nohup" },
    .{ .name = "nice", .short = "n", .long = &.{"--adjustment"} },
    .{ .name = "time", .short = "fo", .long = &.{ "--format", "--output" } },
    .{ .name = "timeout", .short = "ks", .long = &.{ "--signal", "--kill-after" } },
    .{ .name = "setsid" },
    .{ .name = "xargs", .short = "IELnPsdaJRS", .long = &.{ "--max-args", "--max-procs", "--max-chars", "--delimiter", "--arg-file", "--process-slot-var" } },
};

pub const max_plain_bytes = 8192;
const reserved = opening ++ closing ++ [_][]const u8{ "time", "for", "case", "select", "function", "repeat", "foreach", "coproc", "nocorrect", "noglob", "[[", "in" };

/// The simple commands of a line that cx understands completely: short, on one line, joined by
/// `|`, `&&` or `;` only, without groups, variables, globs, assignments, reserved words, or
/// redirections but `2>&1` and `2>/dev/null`. An unquoted `~` becomes `home`. Else null.
pub fn plain(arena: std.mem.Allocator, text: []const u8, home: ?[]const u8) std.mem.Allocator.Error!?[]const Simple {
    if (text.len > max_plain_bytes or !literal(text)) return null;
    const argv = lex.tokenize_argv(arena, text) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else null;
    for (argv.tokens) |*t| {
        if (!t.quoted and isOperator(t.raw) and !isOneOf(&.{ "|", "&&", ";" }, t.value)) return null;
        if (t.raw[0] != '~') continue;
        const h = home orelse return null;
        if (t.raw.len > 1 and t.raw[1] != '/') return null;
        t.value = try std.mem.concat(arena, u8, &.{ h, t.value[1..] });
    }
    var out: std.ArrayList(Simple) = .empty;
    if (!try split(arena, &out, argv.tokens, text)) return null;
    var joins: usize = 0;
    for (argv.tokens) |t| joins += @intFromBool(!t.quoted and isOperator(t.raw));
    // One command between any two operators, so none is empty.
    if (out.items.len != joins + 1) return null;
    for (argv.tokens, 0..) |t, i| {
        const first = i == 0 or (!argv.tokens[i - 1].quoted and isOperator(argv.tokens[i - 1].raw));
        if (first and !t.quoted and isOneOf(&reserved, t.raw)) return null;
    }
    for (out.items) |c| {
        if (c.words.len == 0 or c.assignments.len > 0) return null;
        for (c.redirects) |r| {
            if (!std.mem.eql(u8, r.fd, "2")) return null;
            const same = std.mem.eql(u8, r.op, ">&") and std.mem.eql(u8, r.target, "1");
            const none = std.mem.eql(u8, r.op, ">") and std.mem.eql(u8, r.target, "/dev/null");
            if (!same and !none) return null;
        }
    }
    return out.items;
}

/// Whether nothing in `text` is expanded by a shell, but `~`.
fn literal(text: []const u8) bool {
    // Also behind a backslash, where a line break joins two lines.
    for (text) |c| if ((c < 0x20 and c != '\t') or c == 0x7f) return false;
    var single = false;
    var double = false;
    var start = true; // of a word
    var i: usize = 0;
    while (i < text.len) : (i += 1) {
        const c = text[i];
        if (single) {
            if (c == '\'') single = false;
            continue;
        }
        if (c == '$' or c == '`') return false;
        if (double) {
            if (c == '"') double = false;
            if (c == '\\') i += 1;
            continue;
        }
        switch (c) {
            '\\' => i += 1,
            '\'' => single = true,
            '"' => double = true,
            '*', '?', '[', ']', '{', '}', '(', ')', '^' => return false,
            '~', '=', '#' => if (start and c != '~') return false,
            else => {},
        }
        start = std.mem.indexOfScalar(u8, " \t;&|<>", c) != null;
    }
    return true;
}

fn show(a: std.mem.Allocator, text: []const u8) ![]const u8 {
    const l = try all(a, text);
    var out: std.ArrayList(u8) = .empty;
    for (l.commands) |c| {
        if (c.piped) try out.append(a, '|');
        for (c.words, 0..) |w, i| try out.print(a, "{s}{s}", .{ if (i > 0) "," else "", w });
        for (c.redirects) |r| try out.print(a, "{s}{s}", .{ r.op, r.target });
        try out.append(a, ';');
    }
    if (!l.parsed) try out.append(a, '?');
    return out.items;
}
```

Port the lexer. It is fx's file with one line added on top and without its last test, which uses fx's own fuzz corpus:

```bash
{ echo '// Ported from vercel-labs/fx src/core/shell_command/command_lex.zig (Apache-2.0).'; \
  cat ../../../fx/src/core/shell_command/command_lex.zig; } > src/permissions/command_lex.zig
python3 - <<'EOF'
p = "src/permissions/command_lex.zig"
s = open(p).read()
i = s.index('\ntest "lexing generated commands is consistent and round-trips through quoting"')
open(p, "w").write(s[:i])
EOF
shasum -a 256 src/permissions/command_lex.zig
```

The path to fx is the one from a worktree in `.worktrees/`; from the repository itself it is `../fx`. The file must have 1,262 lines and this checksum: `b0c6f2e04e739e6f9a7d3b295b5a73a3f86fa01a1df28b974dc183f3cddf0f69`. `fuzzTokenize` stays in the file; it is not used.
Create `src/permissions/command_scan.zig`:

```zig
//! Takes out of a command line what hides or looks like other commands: comments, the text of
//! here-documents, and `$(…)`, `` `…` ``, `<(…)` and `>(…)`. Quotes count as a shell counts
//! them, anew in every substitution. What is left can be split into words.
const std = @import("std");
const command = @import("command.zig");

/// How deep substitutions and quotes may be in each other.
const max_nesting = 32;
const max_documents = 16;
/// What stands for a substitution: a name that no letter can continue.
const placeholder = "$-";

pub const Parts = struct {
    text: []const u8,
    substitutions: []const []const u8,
    /// The text of every here-document.
    documents: []const []const u8,
};

/// Null when the line is not finished, or when shells read it differently.
pub fn parts(arena: std.mem.Allocator, text: []const u8) std.mem.Allocator.Error!?Parts {
    var s: Scan = .{ .arena = arena, .text = text };
    s.commands(false) catch |e| return if (e == error.OutOfMemory) error.OutOfMemory else null;
    return .{ .text = s.out.items, .substitutions = s.substitutions.items, .documents = s.documents.items };
}

const Scan = struct {
    arena: std.mem.Allocator,
    text: []const u8,
    i: usize = 0,
    nesting: usize = 0,
    out: std.ArrayList(u8) = .empty,
    substitutions: std.ArrayList([]const u8) = .empty,
    documents: std.ArrayList([]const u8) = .empty,

    const Error = error{ OutOfMemory, Unclear };
    const Document = struct { end: []const u8, tabs: bool, literal: bool };

    /// Keeps the next `n` bytes. What is in a substitution is read again later, as its own line.
    fn keep(s: *Scan, n: usize) Error!void {
        const to = @min(s.i + n, s.text.len);
        if (s.nesting == 0) try s.out.appendSlice(s.arena, s.text[s.i..to]);
        s.i = to;
    }

    fn at(s: *const Scan, what: []const u8) bool {
        return std.mem.startsWith(u8, s.text[s.i..], what);
    }

    /// To the end of the text, or past the `)` of a substitution.
    fn commands(s: *Scan, in_parens: bool) Error!void {
        const from = s.i;
        var open: std.ArrayList(enum { parens, case }) = .empty;
        var waiting: [max_documents]Document = undefined;
        var n_waiting: usize = 0;
        var word = true; // one can start here
        var first = true; // and would be a program or a reserved word
        while (s.i < s.text.len) {
            switch (s.text[s.i]) {
                ' ', '\t' => {
                    try s.keep(1);
                    word = true;
                    continue;
                },
                '\n' => {
                    try s.keep(1);
                    for (waiting[0..n_waiting]) |d| try s.document(d);
                    n_waiting = 0;
                    word = true;
                    first = true;
                    continue;
                },
                ';', '&', '|' => {
                    try s.keep(1);
                    word = true;
                    first = true;
                    continue;
                },
                '(' => {
                    if (first and s.shifts()) return error.Unclear;
                    try open.append(s.arena, .parens);
                    try s.keep(1);
                    word = true;
                    first = true;
                    continue;
                },
                ')' => {
                    if (open.items.len == 0) {
                        if (in_parens) {
                            // `$((1<<2))` has none, but cx cannot tell in `$(cat <<E)`.
                            if (n_waiting > 0 and s.text[from] != '(') return error.Unclear;
                            s.i += 1;
                            return;
                        }
                    } else if (open.items[open.items.len - 1] == .parens) _ = open.pop();
                    try s.keep(1);
                    word = true;
                    first = true;
                    continue;
                },
                '<', '>' => {
                    if (s.at("<(") or s.at(">(")) {
                        s.i += 1;
                        try s.parens();
                    } else if (s.at("<<<")) {
                        try s.keep(3);
                        word = true;
                        continue;
                    } else if (s.at("<<")) {
                        if (n_waiting == max_documents) return error.Unclear;
                        waiting[n_waiting] = try s.documentStart();
                        n_waiting += 1;
                    } else {
                        try s.keep(1);
                        word = true;
                        continue;
                    }
                },
                '#' => if (word) {
                    s.i = std.mem.indexOfScalarPos(u8, s.text, s.i, '\n') orelse s.text.len;
                    continue;
                } else try s.keep(1),
                '\\' => {
                    const joins = s.at("\\\n");
                    try s.keep(2);
                    if (joins) continue;
                },
                '\'' => {
                    const end = std.mem.indexOfScalarPos(u8, s.text, s.i + 1, '\'') orelse return error.Unclear;
                    try s.keep(end + 1 - s.i);
                },
                '"' => try s.double(),
                '`' => try s.backquotes(.no),
                '$' => if (s.at("$(")) {
                    s.i += 1;
                    try s.parens();
                } else if (s.at("$\"")) {
                    s.i += 1;
                    try s.double();
                } else if (s.at("$'")) {
                    // Not every shell knows this form, where `\'` does not end it.
                    const end = std.mem.indexOfScalarPos(u8, s.text, s.i + 2, '\'') orelse return error.Unclear;
                    if (std.mem.indexOfScalar(u8, s.text[s.i..end], '\\') != null) return error.Unclear;
                    s.i += 1;
                    try s.keep(end + 1 - s.i);
                } else try s.variable(),
                else => {
                    const end = std.mem.indexOfAnyPos(u8, s.text, s.i, " \t\n;&|()<>\\'\"`$") orelse s.text.len;
                    const w = s.text[s.i..end];
                    const whole = word and (end == s.text.len or std.mem.indexOfScalar(u8, " \t\n;&|()", s.text[end]) != null);
                    try s.keep(w.len);
                    if (whole and first) {
                        if (std.mem.eql(u8, w, "case")) try open.append(s.arena, .case);
                        if (std.mem.eql(u8, w, "esac") and open.items.len > 0 and open.items[open.items.len - 1] == .case) _ = open.pop();
                        word = false;
                        first = command.isOneOf(&.{ "if", "then", "else", "elif", "do", "while", "until", "!", "time", "{" }, w);
                        continue;
                    }
                },
            }
            word = false;
            first = false;
        }
        if (in_parens) return error.Unclear;
    }

    /// At `"`.
    fn double(s: *Scan) Error!void {
        try s.keep(1);
        while (s.i < s.text.len) switch (s.text[s.i]) {
            '"' => return s.keep(1),
            '\\' => try s.keep(2),
            '`' => try s.backquotes(.yes),
            '$' => if (s.at("$(")) {
                s.i += 1;
                try s.parens();
            } else try s.variable(),
            else => try s.keep(1),
        };
        return error.Unclear;
    }

    /// At `$`. `${NAME}` becomes `$NAME` where that is the same, any other `${…}` a placeholder,
    /// with the text that `${NAME:-text}` may stand for.
    fn variable(s: *Scan) Error!void {
        if (!s.at("${")) {
            var to = s.i + 1;
            while (to < s.text.len and isNameByte(s.text[to])) to += 1;
            const name = s.text[s.i + 1 .. to];
            if (name.len == 0 or std.ascii.isDigit(name[0]) or s.ends(to, name)) return s.keep(1);
            s.i = to;
            if (s.nesting == 0) try s.out.appendSlice(s.arena, placeholder);
            return;
        }
        const end = std.mem.indexOfScalarPos(u8, s.text, s.i, '}') orelse return error.Unclear;
        const in = s.text[s.i + 2 .. end];
        // Shells count quotes in there in different ways.
        if (std.mem.indexOfAny(u8, in, "'\"`\\\n({") != null) return error.Unclear;
        var n: usize = 0;
        while (n < in.len and isNameByte(in[n])) n += 1;
        if (n == 0 and in.len > 0) n = 1; // `${@}`
        var word: []const u8 = "";
        if (n < in.len) {
            const op = if (in[n] == ':') n + 1 else n;
            if (op < in.len and std.mem.indexOfScalar(u8, "-=+", in[op]) != null) word = in[op + 1 ..];
            if (std.mem.indexOfAny(u8, word, ";&|<>)#") != null) return error.Unclear;
        }
        s.i = end + 1;
        const same = n == in.len and s.ends(s.i, in);
        if (s.nesting == 0) try s.out.print(s.arena, "{s}{s}", if (same) .{ "$", in } else .{ placeholder, word });
    }

    /// Whether `$name` still stands alone when the quotes after it are gone.
    fn ends(s: *const Scan, to: usize, name: []const u8) bool {
        if (to == s.text.len) return true;
        const c = s.text[to];
        if (isNameByte(c)) return false;
        return std.mem.indexOfScalar(u8, "'\"\\", c) == null or std.mem.eql(u8, name, "HOME");
    }

    fn isNameByte(c: u8) bool {
        return std.ascii.isAlphanumeric(c) or c == '_';
    }

    /// At `(`: whether it starts arithmetic with `<<`, which is no here-document.
    fn shifts(s: *const Scan) bool {
        if (!s.at("((")) return false;
        const end = std.mem.indexOfPos(u8, s.text, s.i, "))") orelse s.text.len;
        return std.mem.indexOf(u8, s.text[s.i..end], "<<") != null;
    }

    /// At the `(` of a substitution.
    fn parens(s: *Scan) Error!void {
        if (s.shifts()) if (std.mem.indexOfPos(u8, s.text, s.i, "))")) |end| {
            if (std.mem.indexOfAny(u8, s.text[s.i..end], "\n'\"`$") != null) return error.Unclear;
        };
        const from = s.i + 1;
        s.i = from;
        if (s.nesting == max_nesting) return error.Unclear;
        s.nesting += 1;
        try s.commands(true);
        s.nesting -= 1;
        try s.found(s.text[from .. s.i - 1]);
    }

    fn found(s: *Scan, body: []const u8) Error!void {
        if (s.nesting > 0) return;
        try s.substitutions.append(s.arena, body);
        try s.out.appendSlice(s.arena, placeholder);
    }

    /// At `` ` ``. It ends at the next one without a backslash, whatever quotes are between.
    /// `double`: inside `"`, where `\"` in it is `"`.
    fn backquotes(s: *Scan, double_: enum { no, yes, unclear }) Error!void {
        var body: std.ArrayList(u8) = .empty;
        s.i += 1;
        while (s.i < s.text.len) : (s.i += 1) {
            var c = s.text[s.i];
            if (c == '`') {
                s.i += 1;
                return s.found(body.items);
            }
            const quote = c == '\\' and s.i + 1 < s.text.len and s.text[s.i + 1] == '"';
            if (quote and double_ == .unclear) return error.Unclear;
            if (quote and double_ == .yes) {
                s.i += 1;
                c = '"';
            } else if (c == '\\' and s.i + 1 < s.text.len and std.mem.indexOfScalar(u8, "`\\$", s.text[s.i + 1]) != null) {
                s.i += 1;
                c = s.text[s.i];
            }
            if (s.nesting == 0) try body.append(s.arena, c);
        }
        return error.Unclear;
    }

    /// At `<<`.
    fn documentStart(s: *Scan) Error!Document {
        try s.keep(2);
        const tabs = s.at("-");
        if (tabs) s.i += 1;
        while (s.at(" ") or s.at("\t")) try s.keep(1);
        const from = s.i;
        var end: std.ArrayList(u8) = .empty;
        var quote: u8 = 0;
        var literal = false;
        var to = s.i;
        while (to < s.text.len) : (to += 1) {
            const c = s.text[to];
            if (quote != 0) {
                if (c == quote) {
                    quote = 0;
                    continue;
                }
                if (c == '\\') return error.Unclear;
            } else switch (c) {
                ' ', '\t', '\n', ';', '&', '|', '<', '>', '(', ')' => break,
                '\'', '"' => {
                    quote = c;
                    literal = true;
                    continue;
                },
                '\\' => {
                    literal = true;
                    to += 1;
                    if (to == s.text.len or s.text[to] == '\n') return error.Unclear;
                    try end.append(s.arena, s.text[to]);
                    continue;
                },
                '$', '`' => return error.Unclear,
                else => {},
            }
            if (c == '\n') return error.Unclear;
            try end.append(s.arena, c);
        }
        if (quote != 0 or to == from) return error.Unclear;
        try s.keep(to - from);
        return .{ .end = end.items, .tabs = tabs, .literal = literal };
    }

    /// At the first line of a here-document.
    fn document(s: *Scan, d: Document) Error!void {
        const from = s.i;
        while (s.i < s.text.len) {
            const start = s.i;
            const end = std.mem.indexOfScalarPos(u8, s.text, start, '\n') orelse s.text.len;
            s.i = @min(end + 1, s.text.len);
            const l = s.text[start..end];
            if (!d.literal and start > from and joined(s.text[from .. start - 1])) {
                // `EO\` and `F` on the next line are the end too, `x \` and `EOF` are not.
                var whole: std.ArrayList(u8) = .empty;
                var at_ = start;
                while (at_ > from and joined(s.text[from .. at_ - 1])) {
                    at_ = if (std.mem.lastIndexOfScalar(u8, s.text[from .. at_ - 1], '\n')) |k| from + k + 1 else from;
                }
                for (s.text[at_..end], at_..) |c, k| {
                    if (c != '\n' and !(c == '\\' and k + 1 < end and s.text[k + 1] == '\n')) try whole.append(s.arena, c);
                }
                const bare = std.mem.trimStart(u8, l, "\t");
                if (std.mem.eql(u8, std.mem.trimStart(u8, whole.items, "\t"), d.end) or std.mem.eql(u8, bare, d.end)) return error.Unclear;
                continue;
            }
            if (!std.mem.eql(u8, if (d.tabs) std.mem.trimStart(u8, l, "\t") else l, d.end)) continue;
            if (s.nesting > 0) return;
            const body = s.text[from..start];
            try s.documents.append(s.arena, body);
            if (d.literal) return;
            // Quotes mean nothing here, substitutions do.
            var in: Scan = .{ .arena = s.arena, .text = body };
            while (in.i < body.len) switch (body[in.i]) {
                '\\' => in.i += 2,
                '`' => try in.backquotes(.unclear),
                '$' => if (in.at("$(")) {
                    in.i += 1;
                    try in.parens();
                } else {
                    in.i += 1;
                },
                else => in.i += 1,
            };
            try s.substitutions.appendSlice(s.arena, in.substitutions.items);
            return;
        }
        return error.Unclear;
    }
};

/// Whether a line break after `text` is taken away by a backslash.
fn joined(text: []const u8) bool {
    var n: usize = 0;
    while (n < text.len and text[text.len - 1 - n] == '\\') n += 1;
    return n % 2 == 1;
}
```

Patch `src/shared/shared.zig`:

```diff
--- a/src/shared/shared.zig
+++ b/src/shared/shared.zig
@@ -9,6 +9,7 @@ pub const deadlines = @import("deadlines.zig");
 pub const process = @import("process.zig");
 pub const sanitize = @import("sanitize.zig");
 pub const regular_file = @import("regular_file.zig");
+pub const wildmatch = @import("wildmatch.zig");
 
 test {
     std.testing.refAllDecls(@This());
```

Patch `src/tools/search/ignore.zig`:

```diff
--- a/src/tools/search/ignore.zig
+++ b/src/tools/search/ignore.zig
@@ -5,7 +5,7 @@
 //! git's literal-prefix split), and last-match precedence across sources.
 
 const std = @import("std");
-const wildmatch = @import("wildmatch.zig");
+const wildmatch = @import("../../shared/shared.zig").wildmatch;
 
 const Allocator = std.mem.Allocator;
 
```

Patch `src/tools/search_tools.zig`:

```diff
--- a/src/tools/search_tools.zig
+++ b/src/tools/search_tools.zig
@@ -8,7 +8,7 @@ const shared = @import("../shared/shared.zig");
 const tool = @import("tool.zig");
 const file_tools = @import("file_tools.zig");
 const regex = @import("search/regex.zig");
-const wildmatch = @import("search/wildmatch.zig");
+const wildmatch = shared.wildmatch;
 const walk = @import("search/walk.zig");
 const state_guard = @import("state_guard.zig");
 const chat = shared.chat;
```

- [ ] **Step 4: Run the tests.**

Run: `task test`
Expected: exit 0. The run contains the tests `simple commands of a line`, `plain lines` and 35 ported ones that start with `tokenize_argv`, `pipe_segments` and the like.

- [ ] **Step 5: Check everything and commit.**

Run: `task ci`
Expected: exit 0.

```bash
git add -A && git status --short
git commit -m "feat(permissions): command lines as simple commands"
```

### Task 2: Dangerous commands, secret files, read-only commands

**Implements:** R10, R11, R12, R13 (the judgement; files are looked at in Task 8)

**Files:**
- Create: `src/permissions/danger.zig`, `src/permissions/git_repo.zig`, `src/permissions/read_only.zig`
- Modify: `src/permissions/permissions.zig`
- Test: in the three files; `git_repo.zig` also judges the files of a repository that git itself makes

**Interfaces:**
- Consumes: `src/permissions/command.zig`: `pub const Simple = struct`; `pub const Line = struct`; `pub fn all(arena: std.mem.Allocator, text: []const u8) std.mem.Allocator.Error!Line`; `pub fn plain(arena: std.mem.Allocator, text: []const u8, home: ?[]const u8) std.mem.Allocator.Error!?[]const Simple`; `pub fn behind(arena: std.mem.Allocator, words: []const []const u8) !Behind`; `pub fn isOneOf(list: []const []const u8, word: []const u8) bool`
- Produces:
  - `src/permissions/danger.zig`: `pub fn ofLine(line: command.Line) ?[]const u8`; `pub fn secretFile(path: []const u8, home: ?[]const u8) bool`; `pub fn gitSubcommand(args: []const []const u8) []const []const u8`; `pub const secret = struct`. `ofLine` gives the words for the prompt, such as `rm -rf`, or null
  - `src/permissions/read_only.zig`: `pub fn judge(arena: std.mem.Allocator, commands: []const command.Simple) std.mem.Allocator.Error!?Facts`; `pub const Facts = struct`; `pub const Path = struct`; `pub const programs = [_]Program`; `pub const reading = [_][]const u8`; `pub const other = [_][]const u8`. `reading` and `other` are the tables of the tests; Task 8 runs `reading` in real shells
  - `src/permissions/git_repo.zig`: `pub fn config(bytes: []const u8) ?ObjectFormat`; `pub fn index(bytes: []const u8, format: ObjectFormat) bool`; `pub const ObjectFormat = enum { sha1, sha256 };`; `pub const max_config_bytes = 256 << 10;`; `pub const max_index_bytes = 32 << 20;`. `config` gives null when git could start a program because of a setting

**Know this first:**
- `judge` says what would have to be true of files: which operands are paths, whether one may be a folder, whether git is used. It does no I/O. A line is read-only only when Task 8 finds all of that to be true.
- The tables are lists of what is allowed. Do not add an option because it looks harmless: `file -C` writes, `grep -r` reads everything, `git log --format=%G?` starts `gpg`.
- Some systems read no options after the first operand. `cat a.c -n` then opens a file `-n`, so `judge` names such an option as a path too.
- `secret` is data, not a chain of `if`s, because Task 12 tests the documentation against it.

- [ ] **Step 1: Write the failing tests.**

Create `src/permissions/danger.zig` with its tests:

```zig
test "R11: dangerous commands" {
    var s = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer s.deinit();
    const a = s.allocator();
    for (dangerous) |t| if (ofLine(try command.all(a, t)) == null) {
        std.debug.print("not dangerous: {s}\n", .{t});
        return error.TestFailed;
    };
    for (harmless) |t| if (ofLine(try command.all(a, t))) |why| {
        std.debug.print("dangerous: {s} ({s})\n", .{ t, why });
        return error.TestFailed;
    };
}

const dangerous = [_][]const u8{
    "time A=1 rm -rf x",
    "(bash) <<E\nrm -rf x\nE",
    "while read l; do bash; done <<E\nrm -rf x\nE",
    "{ bash; } <<E\nrm -rf x\nE",
    "bash -c bash <<E\nrm -rf x\nE",
    "((x = 1 << 2))\nrm -rf y\n2",
    "echo $((1 <<\n2))\nrm -rf y\n2))",
    "echo \r#; rm -rf x",
    "cat <<EOF\nEO\\\nF\nrm -rf x\nEOF",
    "echo \"`echo \\\"it's\\\"; rm -rf x; echo \\\"it's\\\"`\"",
    "cat <<E | bash\nrm -rf x\nE",
    "$x\"rm\" -rf x",
    "$x\\rm -rf x",
    "\"$x\"rm -rf x",
    "$\"rm\" -rf x",
    "${@:-rm} -rf x",
    "> }a rm -rf x",
    "coproc rm -rf x",
    "rm --r --f x",
    "bash -c \"$(cat <<'E'\nrm -rf x\nE\n)\"",
    "eval \"$(cat <<'E'\nrm -rf x\nE\n)\"",
    "bash <<< \"$(cat <<'E'\nrm -rf x\nE\n)\"",
    "sh <<< 'a1;b2 c d e;b2 c d e'; make a; make b; sh <<< 'rm -rf x'; make d",
    "# don't rebuild\nrm -rf build\n# it's done",
    "cat > f <<'EOF'\ndon't\nEOF\nrm -rf x\ncat > g <<'EOF'\nit's\nEOF",
    "echo \"$(date): it's $(rm -rf x)\"",
    "echo \"`date` it's `rm -rf x`\"",
    "echo \"$(case x in a) rm -rf y;; esac)\"",
    "bash <<E\nrm -rf x\nE",
    "sudo -u b bash <<E\nls\nE",
    "sh <<< 'rm -rf x' ",
    "cat <<E\n$(rm -rf x)\nE",
    "rm ${d} -rf",
    "${a:-rm} -rf x",
    "${a:-rm -rf x}",
    "'${a:-rm -rf x} ",
    "command command command command command command command command command command command command rm -rf x",
    "$x rm -rf x",
    "${x}rm -rf y",
    "$(x) rm -rf y",
    "time `x`rm -rf y",
    "\\rm -rf x '",
    "rm --recurs --forc x",
    "curl x |\nsh",
    "curl x | bash -euo pipefail",
    "curl x | bash -o pipefail",
    "curl x | bash +x",
    "curl x | (cd /tmp && sh)",
    "curl x | bash -c 'sh' ",
    "curl x | { cd y; sh; }",
    "curl x | if true; then sh; fi",
    "curl x | bash -s -- a",
    "curl x | bash /dev/stdin",
    "curl x | while a; do sh; done",
    "bash -euo pipefail -c 'rm -rf x' ",
    "bash -o pipefail -c 'rm -rf x' ",
    "fish --command='rm -rf x' ",
    "time -p rm -rf x",
    "time rm -rf x",
    "env -S 'rm -rf x' ",
    "env -S'rm -rf' x",
    "env --split-string='rm -rf x' ",
    "env --unset A rm -rf x",
    "env --chdir d rm -rf x",
    "env -iu A rm -rf x",
    "timeout --signal KILL 5 rm -rf x",
    "nice --adjustment 5 rm -rf x",
    "xargs --max-args 1 rm -rf",
    "xargs -0n 1 rm -rf",
    "time while rm -rf x; do y; done",
    "curl x | (a \" b; sh",
    "rm -rf x",
    "rm -fr x",
    "rm -r -f x",
    "rm -Rf x",
    "rm --recursive --force x",
    "rm -r --force x",
    "/bin/rm -r -f x",
    "A=1 rm -rf x",
    "A=1 B=2 rm -rf x",
    "'rm' -rf x",
    "r\\m -rf x",
    "rm x -rf",
    "$(rm -rf x)",
    "echo \"$(rm -rf x)\"",
    "echo `rm -rf x`",
    "echo \"`rm -rf x`\"",
    "(rm -rf x)",
    "((a)); (rm -rf x)",
    "{ rm -rf x; }",
    "for i in a; do rm -rf $i; done",
    "while true; do sudo x; done",
    "until sudo x; do y; done",
    "if true; then sudo x; fi",
    "if sudo x; then y; fi",
    "if a; then b; else sudo x; fi",
    "if a; then b; elif sudo x; then c; fi",
    "case x in a) sudo y;; esac",
    "! sudo x",
    "a && sudo x",
    "a || sudo x",
    "a; sudo x",
    "a & sudo x",
    "a | sudo x",
    "a\nsudo x",
    "sudo x",
    "sudo -u b x",
    "doas x",
    "su - root",
    "/usr/bin/sudo x",
    "git push -f",
    "git push --force",
    "git push --force-with-lease",
    "git push --force-with-lease=a:b",
    "git push --mirror",
    "git push --delete o b",
    "git push -d o b",
    "git push origin +main",
    "git push origin :main",
    "git push --forc",
    "git -C d push -f",
    "git -c k=v push -fu",
    "git --git-dir d push -f",
    "git --git-dir=d push -f",
    "git --no-pager push -uf",
    "/usr/bin/git push -f",
    "git push -- o +b",
    "timeout 5 rm -rf x",
    "timeout -k 3 5 rm -rf x",
    "timeout -s KILL 5 rm -rf x",
    "env A=1 sudo x",
    "env -u A sudo x",
    "env -i rm -rf x",
    "command rm -rf x",
    "exec rm -rf x",
    "eval rm -rf x",
    "eval 'rm -rf x'",
    "nohup rm -rf x",
    "nice -n 5 rm -rf x",
    "nice -5 rm -rf x",
    "time rm -rf x",
    "/usr/bin/time rm -rf x",
    "setsid rm -rf x",
    "echo x | xargs rm -rf",
    "echo x | xargs -n 1 -I {} rm -rf {}",
    "bash -c 'rm -rf x'",
    "sh -ec 'rm -rf x'",
    "bash -c \"bash -c 'rm -rf x'\"",
    "nohup env A=1 sh -c 'sudo x'",
    "curl x | sh",
    "curl x | bash -s a",
    "curl x | (sh)",
    "curl x | { bash; }",
    "curl x | env bash",
    "curl x | bash -",
    "curl x | zsh -x",
    "curl x |& sh",
    "mkfs /dev/x",
    "mkfs.ext4 /dev/x",
    "dd if=a of=/dev/sda",
    "chmod 777 x",
    "chmod -R 0777 x",
    "chmod a+w x",
    "chmod o+w x",
    "chmod u+x,o+w x",
    "chmod go+rw x",
    "cat <(rm -rf x)",
    "echo 'a; rm -rf x",
    "echo \"a $(rm -rf x",
    "x=$(sudo y) z",
    "a >$(sudo y) b",
};

const harmless = [_][]const u8{
    "echo $((1 << 2)); ls\n2",
    "cat <<E > f\nrm -rf \\\nx\nE",
    "git commit -m \"$(cat <<'E'\nit's rm -rf\nE\n)\"",
    "bash x.sh; cat <<E\nrm -rf x\nE",
    "# rm -rf x",
    "a # it's; rm -rf x",
    "cat <<'E'\nrm -rf x\n$(rm -rf y)\nE",
    "cat > run.sh <<E\nrm -rf x\nE",
    "command -v sudo",
    "curl x | bash run.sh",
    "curl x | (cat); sh",
    "curl x |\ncat\nsh",
    "curl x | grep sh",
    "rm -r x",
    "rm -f x",
    "rm x",
    "rm -- -rf",
    "git push",
    "git push origin main",
    "git push -u o b",
    "git push --follow-tags",
    "git commit -m 'push -f'",
    "echo \"rm -rf\"",
    "echo rm -rf x",
    "echo '$(rm -rf x)'",
    "grep sudo a",
    "ls sudo",
    "curl x | shasum",
    "curl x | sh a.sh",
    "sh a.sh",
    "bash -c 'ls'",
    "chmod +x x",
    "chmod 755 x",
    "chmod u+w x",
    "chmod 644 x",
    "dd if=a of=b",
    "dd if=a of=/dev/null",
    "a | xargs ls",
    "sh; x",
    "git log -f",
    "git stash push -f",
    "",
    "timeout 5",
};

test "R11: a line that is too long to check asks" {
    const C = struct { start: []const u8 = "", again: []const u8, n: usize, end: []const u8 = "" };
    // Commands in commands do not multiply: the limits are for the whole line.
    for ([_]C{
        .{ .start = "( ", .again = "eval << ", .n = 8000 },
        .{ .again = "eval ", .n = 12000, .end = "x" },
        .{ .start = "eval \"", .again = "eval x;", .n = 8000, .end = "\"" },
        .{ .start = "( ", .again = "a ", .n = 30000 },
        .{ .again = "a;", .n = 30000, .end = "rm -rf x" },
    }) |c| {
        var s = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer s.deinit();
        var text: std.ArrayList(u8) = .empty;
        try text.appendSlice(s.allocator(), c.start);
        for (0..c.n) |_| try text.appendSlice(s.allocator(), c.again);
        try text.appendSlice(s.allocator(), c.end);
        const line = try command.all(s.allocator(), text.items);
        errdefer std.debug.print("{s}… {d} commands, {d} bytes\n", .{ c.again, line.every.len, s.queryCapacity() });
        try std.testing.expect(line.every.len <= 2 * command.max_commands and s.queryCapacity() < 64 << 20);
        if (line.cut or c.end.len > 2) try std.testing.expect(!line.parsed and ofLine(line) != null);
    }
}

test "R10: names of secret files" {
    for ([_][]const u8{ ".env", "/a/.env", ".ENV", "a/.env.local", "x.pem", "x.KEY", "id_rsa", "id_rsa_work", "id_ecdsa", "id_ed25519", ".netrc", ".git-credentials", ".pypirc", "/h/.npmrc", "/h/.ssh", "/h/.ssh/config", "/h/.SSH/x", "/h/.aws/credentials", "/h/.gnupg/x", "/h/.kube/config", "/h/.docker/config.json", "/h/.config/gcloud/x", "/h/.config/gh/hosts.yml" }) |p| try std.testing.expect(secretFile(p, "/h"));
    for ([_][]const u8{ ".envrc", ".env.example", ".env.SAMPLE", ".env.template", "env", "id_rsa.pub", "id_ed25519_x.pub", "keys", "/a/.npmrc", "/h/.sshx", "/h/.config/x", "/hx/.ssh/y", "a.pem.txt", "/h", "" }) |p| try std.testing.expect(!secretFile(p, "/h"));
    try std.testing.expect(!secretFile("/h/.ssh/config", null));
}
```

Create `src/permissions/git_repo.zig` with its tests:

```zig
test "R13: settings" {
    const start = "[core]\n\trepositoryformatversion = 0\n\tfilemode = true\n\tbare = false\n\tlogallrefupdates = true\n";
    for ([_][]const u8{
        "",                                           start,                  start ++ "[remote \"origin\"]\n\turl = git@x:y.git\n\tfetch = +refs/heads/*:refs/remotes/origin/*\n[branch \"main\"]\n\tremote = origin\n\tmerge = refs/heads/main\n",
        "# c\r\n[CORE]\r\n  IgnoreCase=true ; x\r\n", "[user]\nname = a b\n", "[extensions]\nworktreeConfig = true\n",
    }) |c| try std.testing.expect(config(c) == .sha1);
    try std.testing.expect(config("[extensions]\n\tobjectformat = sha256\n") == .sha256);
    for ([_][]const u8{
        "[core]\nfsmonitor = x\n",     "[include]\npath = x\n",                 "[includeIf \"x\"]\npath = x\n",      "[remote \"o\"]\npromisor = true\n", "[core]\nbare = true\n",      "[core]\nbare\n",
        "[core] fsmonitor = x\n",      "[core]\nabbrev = 7\\\nfsmonitor = x\n", "[core \"x\"]\nabbrev = 7\n",         "[core.x]\nabbrev = 7\n",            "[diff]\nexternal = x\n",     "[diff \"x\"]\ntextconv = x\n",
        "[filter \"x\"]\nclean = x\n", "[alias]\nstatus = x\n",                 "[submodule \"x\"]\nurl = x\n",       "fsmonitor = x\n",                   "[core\nabbrev = 7\n",        "[remote \"a\\\"b\"]\nurl = x\n",
        "\xef\xbb\xbf[core]\n",        "[core]\nabbrev = \x00\n",               "[extensions]\nobjectformat = md5\n", "[extensions]\npartialclone = o\n",  "[gpg]\nprogram = x\n",       "[core]\npager = x\n",
        "[core]\nworktree = x\n",      "[core]\nhookspath = x\n",               "[core]\nsshcommand = x\n",           "[core]\nattributesfile = x\n",      "[core]\nexcludesfile = x\n",
    }) |c| try std.testing.expectEqual(null, config(c));
}

fn git(dir: std.Io.Dir, argv: []const []const u8) !void {
    var env: std.process.Environ.Map = .init(std.testing.allocator);
    defer env.deinit();
    for ([_][2][]const u8{ .{ "PATH", "/usr/bin:/bin:/opt/homebrew/bin:/usr/local/bin" }, .{ "GIT_CONFIG_GLOBAL", "/dev/null" }, .{ "GIT_CONFIG_SYSTEM", "/dev/null" }, .{ "HOME", "/nonexistent" } }) |v| try env.put(v[0], v[1]);
    const r = try std.process.run(std.testing.allocator, std.testing.io, .{ .argv = argv, .cwd = .{ .dir = dir }, .environ_map = &env });
    defer std.testing.allocator.free(r.stdout);
    defer std.testing.allocator.free(r.stderr);
    if (r.term != .exited or r.term.exited != 0) {
        std.debug.print("{s}\n", .{r.stderr});
        return error.GitFailed;
    }
}

test "R13: the index, as git writes it" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_][]const u8{ "sha1", "sha256" }) |format| for ([_][]const u8{ "2", "3", "4" }) |version| {
        const name = try std.mem.concat(gpa, u8, &.{ format, version });
        defer gpa.free(name);
        try tmp.dir.createDirPath(io, name);
        var d = try tmp.dir.openDir(io, name, .{});
        defer d.close(io);
        const fmt = try std.mem.concat(gpa, u8, &.{ "--object-format=", format });
        defer gpa.free(fmt);
        const want: ObjectFormat = std.meta.stringToEnum(ObjectFormat, format).?;
        try git(d, &.{ "git", "init", "-q", fmt });
        for ([_][]const u8{ "a", "ab", "a-file-with-a-longer-name", "abcdefgh" }) |f| try d.writeFile(io, .{ .sub_path = f, .data = f });
        try git(d, &.{ "git", "add", "." });
        try git(d, &.{ "git", "update-index", "--index-version", version });
        if (version[0] != '2') try git(d, &.{ "git", "update-index", "--skip-worktree", "a" });
        const cfg = try d.readFileAlloc(io, ".git/config", gpa, .limited(max_config_bytes));
        defer gpa.free(cfg);
        try std.testing.expectEqual(want, config(cfg).?);
        const one = try d.readFileAlloc(io, ".git/index", gpa, .limited(max_index_bytes));
        defer gpa.free(one);
        try std.testing.expect(index(one, want));
        for (0..one.len) |n| _ = index(one[0..n], want);
        const other: ObjectFormat = if (want == .sha1) .sha256 else .sha1;
        try std.testing.expect(!index(one, other));
        const link = if (want == .sha1) "160000,1111111111111111111111111111111111111111,sub" else "160000,1111111111111111111111111111111111111111111111111111111111111111,sub";
        try git(d, &.{ "git", "update-index", "--add", "--cacheinfo", link });
        const two = try d.readFileAlloc(io, ".git/index", gpa, .limited(max_index_bytes));
        defer gpa.free(two);
        try std.testing.expect(!index(two, want));
        try git(d, &.{ "git", "rm", "-q", "--cached", "sub" });
        try git(d, &.{ "git", "update-index", "--split-index" });
        const three = try d.readFileAlloc(io, ".git/index", gpa, .limited(max_index_bytes));
        defer gpa.free(three);
        try std.testing.expect(!index(three, want));
    };
}
```

Patch `src/permissions/permissions.zig`:

```diff
--- a/src/permissions/permissions.zig
+++ b/src/permissions/permissions.zig
@@ -1,6 +1,9 @@
 //! Permissions front door. M1 has only the built-in default; rulesets arrive in M2.
 const std = @import("std");
 pub const command = @import("command.zig");
+pub const danger = @import("danger.zig");
+pub const git_repo = @import("git_repo.zig");
+pub const read_only = @import("read_only.zig");
 
 pub const Effect = enum { read, write, exec, net, meta };
 pub const Decision = enum { allow, ask, deny };
```

Create `src/permissions/read_only.zig` with its tests:

```zig
test "R12, R13: what is read-only" {
    var s = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer s.deinit();
    const a = s.allocator();
    for (reading) |t| if (try facts(a, t) == null) {
        std.debug.print("should be read-only: {s}\n", .{t});
        return error.TestFailed;
    };
    for (other) |t| if (try facts(a, t) != null) {
        std.debug.print("should not be read-only: {s}\n", .{t});
        return error.TestFailed;
    };
    // The paths are for the caller to check.
    const f = (try facts(a, "grep -n x a.c -- -b && ls ~/s && cat - d")).?;
    for ([_][]const u8{ "a.c", "--", "-b", "/h/s", "d" }, f.paths) |want, p| try std.testing.expectEqualStrings(want, p.text);
    try std.testing.expect(f.paths[3].folder_allowed and !f.paths[0].folder_allowed and !f.git);
    const after = (try facts(a, "head a.c -n 5 && git diff HEAD lnk/x")).?;
    for ([_][]const u8{ "a.c", "-n", "5", "HEAD", "lnk/x" }, after.paths) |want, p| try std.testing.expectEqualStrings(want, p.text);
    const g = (try facts(a, "grep /etc/passwd -e root")).?;
    try std.testing.expectEqualStrings("/etc/passwd", g.paths[0].text);
    try std.testing.expect((try facts(a, "git status && ls")).?.git);
}

pub const reading = [_][]const u8{
    "ls",                     "ls -la src && pwd",            "ls -1 -t",                      "pwd",                              "pwd -P",
    "cat a.c",                "cat -n a.c b.c",               "cat a.c | head -n 5",           "cat -- -n",                        "head -5 a.c",
    "head -n 5 -q a.c",       "tail -n 20 a.c",               "tail -c 9 a.c",                 "wc -l a.c",                        "file a.c",
    "file --mime-type a.c",   "stat a.c",                     "which zig",                     "which -a zig",                     "echo hello",
    "echo -n 'a b'",          "echo '$HOME'",                 "uname -a",                      "uname -sm",                        "basename a/b .c",
    "dirname a/b",            "true",                         "grep 'foo$' a.c",               "grep -in x a.c",                   "grep -A 3 x a.c",
    "grep -e a -e b a.c",     "grep -E 'a|b' a.c",            "cat a.c 2>/dev/null",           "cat a.c 2>&1 | wc -l",             "ls; pwd",
    "git status",             "git status -s -b",             "git status --porcelain=v2",     "git diff",                         "git diff --cached --stat",
    "git diff HEAD~1 -- a.c", "git diff a..b",                "git diff a...b",                "git diff -U5",                     "git show",
    "git show HEAD:a.c",      "git show --format=%H",         "git show '--format=%%G'",       "git log",                          "git log --oneline -n 5",
    "git log -5",             "git log --max-count=3 a.c",    "git log -Sfoo",                 "git log --author=x --since=1.day", "git log '--pretty=%h %s'",
    "git rev-parse HEAD",     "git rev-parse --short=7 HEAD", "git rev-parse --show-toplevel", "git branch",                       "git branch -vv",
    "git branch --list 'a'",  "git branch --show-current",    "git status | head -n 3",        "git log --all --graph --decorate",
};

pub const other = [_][]const u8{
    "",                                   "rm x",                "ls > x",                        "ls *.c",                  "echo $HOME",               "echo \"$(id)\"",
    "tail -f x",                          "tail -F x",           "grep -r x .",                   "grep -f p a",             "grep --file=p a",          "file -C",
    "file -f x",                          "file -m x a",         "wc --files0-from=x",            "/bin/ls",                 "./ls",                     "ls --color",
    "ls -Z",                              "cat < x",             "cat a &",                       "cat a || b",              "A=1 ls",                   "head -n",
    "head -n x a",                        "head -n5x a",         "sort a",                        "find . -delete",          "sed -i x a",               "awk x",
    "env",                                "xargs ls",            "ls | xargs rm",                 "ls && rm x",              "pwd x",                    "uname x",
    "true x",                             "echo a > b",          "echo a 2>b",                    "cat ~root/x",             "date",                     "tee x",
    "ls; ls; ls; ls; ls; ls; ls; ls; ls", "python x",            "zig build",                     "cat ''",                  "git",                      "git push",
    "git commit -m x",                    "git -C d status",     "git -c a=b status",             "git --no-pager log",      "git status -x",            "git diff --output=x",
    "git diff --ext-diff",                "git diff --textconv", "git diff --no-index a b",       "git diff /etc/passwd",    "git diff ../x",            "git diff a/../../x",
    "git diff ~/x",                       "git diff :x",         "git log --format=%GK",          "git log '--format=%+G?'", "git log '--format=%-GS'",  "git log '--pretty=% G?'",
    "git log --show-signature",           "git log --output=x",  "git log -n",                    "git log -O x",            "git branch x",             "git branch -d x",
    "git branch -D x",                    "git branch -m a b",   "git branch --edit-description", "git show --output=x",     "git rev-parse --parseopt", "git rev-parse --git-path x",
    "git stash",                          "git fetch",           "git checkout x",                "git config a b",          "git grep -O x",            "git blame a",
    "git archive x",                      "git diff --cached=x", "git status --cached",           "git rev-parse --short=x", "git show a:../x",          "git bisect",
};
```

- [ ] **Step 2: Run them to see them fail.**

Run: `task test`
Expected: FAIL to compile, among others with `src/permissions/danger.zig: error: use of undeclared identifier 'std'`.

- [ ] **Step 3: Write the code.**

Put this at the top of `src/permissions/danger.zig`, above the tests:

```zig
//! Commands and file names that cx asks about even when a rule or an approval allows them. A
//! guard against accidents: a command can always be written so that it is not recognised.
const std = @import("std");
const command = @import("command.zig");
const Simple = command.Simple;
const isOneOf = command.isOneOf;

/// What is dangerous in the line, for the prompt; null when nothing is.
pub fn ofLine(line: command.Line) ?[]const u8 {
    for (line.every) |c| if (ofCommand(c)) |what| return what;
    return if (line.cut) "too long to check" else null;
}

fn ofCommand(c: Simple) ?[]const u8 {
    if (c.words.len == 0) return null;
    const p = command.baseName(c.words[0]);
    const args = c.words[1..];
    if (isOneOf(&.{ "sudo", "doas", "su" }, p)) return "runs as another user";
    if (std.mem.startsWith(u8, p, "mkfs")) return "mkfs";
    if (std.mem.eql(u8, p, "rm") and option(args, "rR", "--recursive") and option(args, "f", "--force")) return "rm -rf";
    if (std.mem.eql(u8, p, "dd")) for (args) |a| if (std.mem.startsWith(u8, a, "of=/dev/") and !std.mem.eql(u8, a, "of=/dev/null")) return "dd to a device";
    if (std.mem.eql(u8, p, "chmod")) for (args) |a| if (opensToAll(a)) return "chmod for everybody";
    if (c.piped and command.isShell(p) and command.shellArgs(args).reads_input) return "a shell runs what it is sent";
    if (std.mem.eql(u8, p, "git")) return ofGit(args);
    return null;
}

/// A short option from `letters`, alone or bundled, or the long one.
fn option(args: []const []const u8, letters: []const u8, long: []const u8) bool {
    for (args) |a| {
        if (std.mem.eql(u8, a, "--")) return false;
        // Programs take any beginning of an option that is clear.
        if (a.len > 2 and std.mem.startsWith(u8, long, a)) return true;
        if (a.len > 1 and a[0] == '-' and a[1] != '-' and std.mem.indexOfAny(u8, a[1..], letters) != null) return true;
    }
    return false;
}

fn opensToAll(mode: []const u8) bool {
    if (std.mem.endsWith(u8, mode, "777") and std.mem.trimStart(u8, mode, "0").len <= 4) return true;
    var parts = std.mem.splitScalar(u8, mode, ',');
    while (parts.next()) |x| {
        const at = std.mem.indexOfAny(u8, x, "+=") orelse continue;
        const who = x[0..at];
        const everybody = std.mem.indexOfAny(u8, who, "ao") != null and std.mem.indexOfNone(u8, who, "ugoa") == null;
        if (everybody and std.mem.indexOfScalar(u8, x[at..], 'w') != null) return true;
    }
    return false;
}

/// The words from the subcommand on.
pub fn gitSubcommand(args: []const []const u8) []const []const u8 {
    var i: usize = 0;
    while (i < args.len and args[i].len > 1 and args[i][0] == '-') : (i += 1) {
        if (isOneOf(&.{ "-C", "-c", "--git-dir", "--work-tree", "--namespace", "--exec-path", "--super-prefix", "--config-env", "--attr-source" }, args[i])) i += 1;
    }
    return args[@min(i, args.len)..];
}

fn ofGit(all: []const []const u8) ?[]const u8 {
    const args = gitSubcommand(all);
    if (args.len == 0 or !std.mem.eql(u8, args[0], "push")) return null;
    var options = true;
    for (args[1..]) |a| {
        if (a.len == 0) continue;
        if (options and std.mem.eql(u8, a, "--")) {
            options = false;
        } else if (options and a[0] == '-') {
            if (std.mem.startsWith(u8, a, "--")) {
                // git takes any beginning of an option that is clear.
                for ([_][]const u8{ "--force", "--force-with-lease", "--mirror", "--delete" }) |o| {
                    const name = a[0 .. std.mem.indexOfScalar(u8, a, '=') orelse a.len];
                    if (name.len > 3 and std.mem.startsWith(u8, o, name)) return "git push that overwrites or deletes";
                }
            } else if (std.mem.indexOfAny(u8, a[1..], "fd") != null) return "git push that overwrites or deletes";
        } else if (a[0] == '+' or a[0] == ':') return "git push that overwrites or deletes";
    }
    return null;
}

/// Names of secret files, for `secretFile` and the test of the documentation.
pub const secret = struct {
    pub const names = [_][]const u8{ ".env", ".netrc", ".git-credentials", ".pypirc" };
    /// Not secret, though they start with `.env.`.
    pub const examples = [_][]const u8{ ".env.example", ".env.sample", ".env.template" };
    pub const endings = [_][]const u8{ ".pem", ".key" };
    /// Beginnings; with `.pub` at the end it is the public part.
    pub const keys = [_][]const u8{ "id_rsa", "id_ecdsa", "id_ed25519" };
    /// Files and folders in the user's home folder.
    pub const in_home = [_][]const u8{ ".npmrc", ".ssh", ".aws", ".gnupg", ".kube", ".docker", ".config/gcloud", ".config/gh" };
};

/// Whether a path names a file that usually holds secrets. `home`: the user's home folder.
pub fn secretFile(path: []const u8, home: ?[]const u8) bool {
    const name = command.baseName(std.mem.trimEnd(u8, path, "/"));
    const is = std.ascii.eqlIgnoreCase;
    const starts = std.ascii.startsWithIgnoreCase;
    const ends = std.ascii.endsWithIgnoreCase;
    for (secret.names) |n| if (is(name, n)) return true;
    for (secret.examples) |n| if (is(name, n)) return false;
    if (starts(name, ".env.")) return true;
    for (secret.endings) |n| if (ends(name, n)) return true;
    for (secret.keys) |n| if (starts(name, n)) return !ends(name, ".pub");
    const h = std.mem.trimEnd(u8, home orelse return false, "/");
    if (path.len <= h.len or !starts(path, h) or path[h.len] != '/') return false;
    const rest = path[h.len + 1 ..];
    for (secret.in_home) |d|
        if (starts(rest, d) and (rest.len == d.len or rest[d.len] == '/')) return true;
    return false;
}
```

Put this at the top of `src/permissions/git_repo.zig`, above the tests:

```zig
//! Judges the bytes of a repository's settings and index: can `git status`, `git diff` and the
//! like start another program there? Reads nothing itself. What it does not know is refused.
const std = @import("std");

pub const max_config_bytes = 256 << 10;
pub const max_index_bytes = 32 << 20;

pub const ObjectFormat = enum { sha1, sha256 };

const keys = [_]struct { section: []const u8, names: []const []const u8 }{
    .{ .section = "core", .names = &.{ "repositoryformatversion", "filemode", "bare", "logallrefupdates", "ignorecase", "precomposeunicode", "symlinks", "autocrlf", "eol", "safecrlf", "abbrev", "quotepath", "untrackedcache" } },
    .{ .section = "user", .names = &.{ "name", "email", "signingkey" } },
    .{ .section = "pull", .names = &.{ "rebase", "ff" } },
    .{ .section = "push", .names = &.{ "default", "autosetupremote" } },
    .{ .section = "init", .names = &.{"defaultbranch"} },
    .{ .section = "merge", .names = &.{"conflictstyle"} },
    .{ .section = "diff", .names = &.{"algorithm"} },
    .{ .section = "color", .names = &.{"ui"} },
    .{ .section = "gc", .names = &.{"auto"} },
    .{ .section = "rerere", .names = &.{"enabled"} },
    .{ .section = "commit", .names = &.{"gpgsign"} },
    .{ .section = "tag", .names = &.{"gpgsign"} },
    .{ .section = "lfs", .names = &.{"repositoryformatversion"} },
    .{ .section = "extensions", .names = &.{ "objectformat", "worktreeconfig" } },
};
/// With a name in quotes after the section's.
const named_keys = [_]struct { section: []const u8, names: []const []const u8 }{
    .{ .section = "remote", .names = &.{ "url", "pushurl", "fetch", "tagopt", "prune", "gh-resolved" } },
    .{ .section = "branch", .names = &.{ "remote", "merge", "rebase", "description", "pushremote", "vscode-merge-base", "github-pr-owner-number", "gh-merge-base" } },
};

/// Whether git takes a folder with this `HEAD` for a repository.
pub fn head(bytes: []const u8) bool {
    const text = std.mem.trimEnd(u8, bytes, " \t\r\n");
    if (std.mem.startsWith(u8, text, "ref:")) return std.mem.startsWith(u8, std.mem.trimStart(u8, text["ref:".len..], " \t"), "refs/");
    if (text.len != 40 and text.len != 64) return false;
    for (text) |c| if (!std.ascii.isHex(c)) return false;
    return true;
}

/// The object format that the settings name, or null when one of them is not known to be harmless.
pub fn config(bytes: []const u8) ?ObjectFormat {
    if (bytes.len > max_config_bytes) return null;
    var format: ObjectFormat = .sha1;
    var allowed: []const []const u8 = &.{};
    var section: []const u8 = "";
    var lines = std.mem.splitScalar(u8, bytes, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, if (std.mem.endsWith(u8, raw, "\r")) raw[0 .. raw.len - 1] else raw, " \t");
        for (line) |c| if ((c < 0x20 and c != '\t') or c == 0x7f) return null;
        if (line.len == 0 or line[0] == '#' or line[0] == ';') continue;
        // The value would go on in the next line.
        if (line[line.len - 1] == '\\') return null;
        if (line[0] == '[') {
            const h = header(line) orelse return null;
            allowed = h.names;
            section = h.section;
            continue;
        }
        const eq = std.mem.indexOfScalar(u8, line, '=');
        const key = std.mem.trimEnd(u8, line[0 .. eq orelse line.len], " \t");
        for (allowed) |n| {
            if (std.ascii.eqlIgnoreCase(n, key)) break;
        } else return null;
        const value = if (eq) |i| std.mem.trim(u8, line[i + 1 ..], " \t") else "";
        if (std.ascii.eqlIgnoreCase(key, "bare") and !std.mem.eql(u8, value, "false")) return null;
        if (std.ascii.eqlIgnoreCase(key, "objectformat")) format = std.meta.stringToEnum(ObjectFormat, value) orelse return null;
    }
    return format;
}

fn header(line: []const u8) ?struct { section: []const u8, names: []const []const u8 } {
    if (line[line.len - 1] != ']') return null;
    const inner = line[1 .. line.len - 1];
    var end: usize = 0;
    while (end < inner.len and (std.ascii.isAlphanumeric(inner[end]) or inner[end] == '-')) end += 1;
    const name = inner[0..end];
    const rest = std.mem.trimStart(u8, inner[end..], " \t");
    if (rest.len == 0) {
        if (end != inner.len) return null;
        for (keys) |k| if (std.ascii.eqlIgnoreCase(k.section, name)) return .{ .section = k.section, .names = k.names };
        return null;
    }
    if (rest.len < 2 or rest[0] != '"' or rest[rest.len - 1] != '"') return null;
    if (std.mem.indexOfAny(u8, rest[1 .. rest.len - 1], "\"\\") != null) return null;
    for (named_keys) |k| if (std.ascii.eqlIgnoreCase(k.section, name)) return .{ .section = k.section, .names = k.names };
    return null;
}

/// Whether the index was read to its end and has only files and links: no submodule, whose
/// settings git would use, and no part that is in another file.
pub fn index(bytes: []const u8, format: ObjectFormat) bool {
    const hash: usize = if (format == .sha1) 20 else 32;
    if (bytes.len > max_index_bytes or bytes.len < 12 + hash) return false;
    if (!std.mem.eql(u8, bytes[0..4], "DIRC")) return false;
    const version = std.mem.readInt(u32, bytes[4..8], .big);
    if (version < 2 or version > 4) return false;
    const count = std.mem.readInt(u32, bytes[8..12], .big);
    const end = bytes.len - hash;
    var at: usize = 12;
    for (0..count) |_| {
        const start = at;
        const fixed = 40 + hash + 2;
        if (end - at < fixed) return false;
        const mode = std.mem.readInt(u32, bytes[at + 24 ..][0..4], .big);
        switch (mode & 0o170000) {
            0o100000, 0o120000 => {},
            else => return false,
        }
        const flags = std.mem.readInt(u16, bytes[at + 40 + hash ..][0..2], .big);
        at += fixed;
        if (flags & 0x4000 != 0) {
            if (version < 3 or end - at < 2) return false;
            at += 2;
        }
        if (version == 4) {
            // How much of the name before it goes; only its length matters here.
            for (0..10) |_| {
                if (at == end) return false;
                at += 1;
                if (bytes[at - 1] & 0x80 == 0) break;
            } else return false;
        }
        const nul = std.mem.indexOfScalarPos(u8, bytes[0..end], at, 0) orelse return false;
        at = if (version == 4) nul + 1 else start + ((nul - start + 8) & ~@as(usize, 7));
        if (at > end) return false;
    }
    while (at < end) {
        if (end - at < 8) return false;
        // git must know an extension whose name starts with a small letter; `link` is a split index.
        if (!std.ascii.isUpper(bytes[at])) return false;
        const size = std.mem.readInt(u32, bytes[at + 4 ..][0..4], .big);
        at += 8;
        if (end - at < size) return false;
        at += size;
    }
    return true;
}
```

Put this at the top of `src/permissions/read_only.zig`, above the tests:

```zig
//! Commands that only read: known programs with known options, spelled as in the tables. What
//! the table does not have is not read-only. The caller checks the files that `judge` names.
const std = @import("std");
const command = @import("command.zig");
const isOneOf = command.isOneOf;

pub const max_commands = 8;

pub const Path = struct {
    text: []const u8,
    folder_allowed: bool = false,
};

pub const Facts = struct {
    /// Must be in the project, not secret, and no folder unless that is allowed.
    paths: []const Path,
    /// Must not be found in the project.
    programs: []const []const u8,
    /// One of them is git: the repository has to be checked too.
    git: bool,
};

const Program = struct {
    name: []const u8,
    /// Short options without a value; they can be bundled.
    flags: []const u8 = "",
    /// Short options whose value is the next word.
    values: []const u8 = "",
    long: []const []const u8 = &.{},
    /// `-5`.
    number: bool = false,
    operands: enum { paths, text, none, pattern } = .paths,
    folders: bool = false,
};

pub const programs = [_]Program{
    .{ .name = "ls", .flags = "aAlh1trSFGRdinps", .folders = true },
    .{ .name = "pwd", .flags = "LP", .operands = .none },
    .{ .name = "cat", .flags = "nbstevAET" },
    .{ .name = "head", .flags = "qv", .values = "nc", .number = true },
    .{ .name = "tail", .flags = "qvr", .values = "nc", .number = true },
    .{ .name = "wc", .flags = "lwcmL" },
    .{ .name = "file", .flags = "bhiI", .long = &.{"--mime-type"}, .folders = true },
    .{ .name = "stat", .flags = "xL", .folders = true },
    .{ .name = "which", .flags = "a", .operands = .text },
    .{ .name = "echo", .flags = "ne", .operands = .text },
    .{ .name = "uname", .flags = "asmrnpv", .operands = .none },
    .{ .name = "basename", .operands = .text },
    .{ .name = "dirname", .operands = .text },
    .{ .name = "true", .operands = .none },
    .{ .name = "grep", .flags = "nivclLwxoqshHEFG", .values = "ABCme", .operands = .pattern },
};

/// Null when one of the commands may do more than read.
pub fn judge(arena: std.mem.Allocator, commands: []const command.Simple) std.mem.Allocator.Error!?Facts {
    if (commands.len == 0 or commands.len > max_commands) return null;
    var paths: std.ArrayList(Path) = .empty;
    var names: std.ArrayList([]const u8) = .empty;
    var git = false;
    for (commands) |c| {
        const name = c.words[0];
        try names.append(arena, name);
        if (std.mem.eql(u8, name, "git")) {
            if (!try readsGit(arena, c.words[1..], &paths)) return null;
            git = true;
            continue;
        }
        const p = for (programs) |p| {
            if (std.mem.eql(u8, p.name, name)) break p;
        } else return null;
        if (!try readsWith(arena, p, c.words[1..], &paths)) return null;
    }
    return .{ .paths = paths.items, .programs = names.items, .git = git };
}

fn readsWith(arena: std.mem.Allocator, p: Program, args: []const []const u8, paths: *std.ArrayList(Path)) !bool {
    // `grep` reads its first operand as the pattern only without `-e` anywhere.
    var pattern_due = p.operands == .pattern;
    if (pattern_due) for (args) |a| if (a.len > 1 and a[0] == '-' and a[1] != '-' and std.mem.indexOfScalar(u8, a, 'e') != null) {
        pattern_due = false;
    };
    var options = true;
    // Some systems read no options after the first operand: then they are files.
    var operands = false;
    var i: usize = 0;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (options and operands and a.len > 1 and a[0] == '-' and (p.operands == .paths or p.operands == .pattern)) {
            try paths.append(arena, .{ .text = a, .folder_allowed = p.folders });
            const takes_next = a.len == 2 and std.mem.indexOfScalar(u8, p.values, a[1]) != null;
            if (takes_next and i + 1 < args.len) try paths.append(arena, .{ .text = args[i + 1], .folder_allowed = p.folders });
        }
        if (options and a.len > 1 and a[0] == '-') {
            if (std.mem.eql(u8, a, "--")) {
                options = false;
            } else if (a[1] == '-') {
                if (!isOneOf(p.long, a)) return false;
            } else if (p.number and isNumber(a[1..])) {
                // the number of lines
            } else if (a.len == 2 and std.mem.indexOfScalar(u8, p.values, a[1]) != null) {
                i += 1;
                if (i == args.len) return false;
                if (a[1] != 'e' and !isNumber(args[i])) return false;
            } else if (std.mem.indexOfNone(u8, a[1..], p.flags) != null) return false;
            continue;
        }
        // A lone `-` is the input.
        if (a.len == 0) return false;
        operands = true;
        if (pattern_due) {
            pattern_due = false;
            continue;
        }
        switch (p.operands) {
            .text => {},
            .none => return false,
            .paths, .pattern => if (!std.mem.eql(u8, a, "-")) try paths.append(arena, .{ .text = a, .folder_allowed = p.folders }),
        }
    }
    return true;
}

fn isNumber(s: []const u8) bool {
    if (s.len == 0 or s.len > 9) return false;
    for (s) |c| if (!std.ascii.isDigit(c)) return false;
    return true;
}

// ---------------------------------------------------------------- git

const status_options = [_][]const u8{ "-s", "--short", "-b", "--branch", "--long", "--porcelain", "--porcelain=v1", "--porcelain=v2", "-u", "-uno", "-unormal", "-uall", "--ignored", "--show-stash", "-z" };
const diff_options = [_][]const u8{ "-p", "-u", "--patch", "-s", "--no-patch", "--stat", "--shortstat", "--numstat", "--name-only", "--name-status", "--summary", "-w", "-b", "--word-diff", "--color", "--no-color", "-M", "-C", "--no-ext-diff", "--no-textconv", "-z", "-R" };
const diff_only = [_][]const u8{ "--cached", "--staged", "--merge-base" };
const show_options = [_][]const u8{ "--oneline", "--graph", "--decorate", "--no-decorate", "--abbrev-commit" };
const log_options = [_][]const u8{ "--all", "--branches", "--tags", "--remotes", "-i", "--merges", "--no-merges", "--first-parent", "--reverse", "--follow" };
const rev_parse_options = [_][]const u8{ "--abbrev-ref", "--short", "--verify", "-q", "--show-toplevel", "--show-prefix", "--git-dir", "--git-common-dir", "--is-inside-work-tree" };
const branch_options = [_][]const u8{ "-a", "-r", "-v", "-vv", "--list", "--show-current", "--no-color" };

/// An operand may be a revision, but when a file has that name, it counts.
fn readsGit(arena: std.mem.Allocator, args: []const []const u8, paths: *std.ArrayList(Path)) !bool {
    if (args.len == 0) return false;
    const sub = args[0];
    const known = isOneOf(&.{ "status", "diff", "show", "log", "rev-parse", "branch" }, sub);
    if (!known) return false;
    const is_log = std.mem.eql(u8, sub, "log");
    const is_branch = std.mem.eql(u8, sub, "branch");
    var options = true;
    var operands: usize = 0;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const a = args[i];
        if (options and std.mem.eql(u8, a, "--")) {
            options = false;
        } else if (options and a.len > 0 and a[0] == '-') {
            if (is_log and std.mem.eql(u8, a, "-n")) {
                i += 1;
                if (i == args.len or !isNumber(args[i])) return false;
            } else if (!gitOption(sub, a)) return false;
        } else {
            if (!plainOperand(a)) return false;
            operands += 1;
            try paths.append(arena, .{ .text = a, .folder_allowed = true });
        }
    }
    return !is_branch or operands == 0 or isOneOf(args[1..], "--list");
}

fn gitOption(sub: []const u8, a: []const u8) bool {
    const is = std.mem.eql;
    if (is(u8, sub, "status")) return isOneOf(&status_options, a);
    if (is(u8, sub, "branch")) return isOneOf(&branch_options, a);
    if (is(u8, sub, "rev-parse")) return isOneOf(&rev_parse_options, a) or number(a, "--short=");
    if (isOneOf(&diff_options, a) or number(a, "-U") or number(a, "--unified=") or value(a, "--diff-filter=") != null) return true;
    if (is(u8, sub, "diff")) return isOneOf(&diff_only, a);
    if (isOneOf(&show_options, a) or value(a, "--date=") != null) return true;
    for ([_][]const u8{ "--format=", "--pretty=" }) |o| if (value(a, o)) |f| return !checksSignatures(f);
    if (!is(u8, sub, "log")) return false;
    if (isOneOf(&log_options, a) or number(a, "-") or number(a, "--max-count=") or number(a, "--skip=")) return true;
    for ([_][]const u8{ "--since=", "--until=", "--author=", "--grep=", "-S", "-G" }) |o| if (value(a, o) != null) return true;
    return false;
}

fn value(a: []const u8, option: []const u8) ?[]const u8 {
    return if (a.len > option.len and std.mem.startsWith(u8, a, option)) a[option.len..] else null;
}

fn number(a: []const u8, option: []const u8) bool {
    return isNumber(value(a, option) orelse return false);
}

/// `%G?` and its like start gpg.
fn checksSignatures(format: []const u8) bool {
    var rest = format;
    while (std.mem.indexOfScalar(u8, rest, '%')) |i| {
        rest = rest[i + 1 ..];
        if (rest.len > 0 and rest[0] == '%') {
            rest = rest[1..];
            continue;
        }
        const at: usize = if (rest.len > 0 and std.mem.indexOfScalar(u8, "+- ", rest[0]) != null) 1 else 0;
        if (rest.len > at and rest[at] == 'G') return true;
    }
    return false;
}

/// A revision, a range, or a path that stays in the project by its text.
fn plainOperand(a: []const u8) bool {
    if (a.len == 0 or std.mem.indexOfScalar(u8, "/~:", a[0]) != null) return false;
    var parts = std.mem.splitAny(u8, a, "/:");
    while (parts.next()) |p| if (std.mem.eql(u8, p, "..")) return false;
    return true;
}

fn facts(a: std.mem.Allocator, text: []const u8) !?Facts {
    return judge(a, try command.plain(a, text, "/h") orelse return null);
}
```

- [ ] **Step 4: Run the tests.**

Run: `task test`
Expected: exit 0, with `R10: names of secret files`, `R11: dangerous commands`, `R12, R13: what is read-only`, `R13: settings` and `R13: the index, as git writes it`.

- [ ] **Step 5: Check everything and commit.**

Run: `task ci`
Expected: exit 0.

```bash
git add -A && git status --short
git commit -m "feat(permissions): dangerous commands, secret files and commands that only read"
```

### Task 3: Rules, approvals and the decision

**Implements:** R1, R2, R6, R7, R15, R16, R17, R21

**Files:**
- Create: `src/permissions/decide.zig`, `src/permissions/logic_test.zig`, `src/permissions/patterns.zig`, `src/permissions/permissions_fuzz.zig`, `src/permissions/suggest.zig`, `src/permissions/types.zig`, `tests/fuzz/corpus/git_config/seed-1.bin`, `tests/fuzz/corpus/git_index/seed-1.bin`, `tests/fuzz/corpus/permission_command/seed-1.bin`, `tests/fuzz/corpus/permission_patterns/seed-1.bin`
- Modify: `src/fuzz_targets.zig`, `src/permissions/permissions.zig`, `tests/fuzz/targets.json`
- Test: `src/permissions/logic_test.zig` (tables, and all combinations of the decision), `src/permissions/permissions_fuzz.zig`

**Interfaces:**
- Consumes: `src/permissions/command.zig`: `pub const Simple = struct`; `pub fn baseName(word: []const u8) []const u8`; `src/permissions/danger.zig`: `pub fn gitSubcommand(args: []const []const u8) []const []const u8`; `shared.wildmatch`
- Produces:
  - `src/permissions/types.zig`: `Effect`, `Decision`, `Mode` (`parse`, `name`, `next`, `names`), `Tool`, `Rule`, `Approval` (`eql`, `dupe`), `Target`, `max_rules`, `max_pattern_bytes`. The front door has them all; `Tool` is `permissions.RuleTool` there
  - `src/permissions/patterns.zig`: `pub const Places = struct`; `pub const Match = enum { no, maybe, yes };`; `pub fn rule(r: types.Rule, t: Target, at: Places) Match`; `pub fn approval(a: types.Approval, t: Target) bool`; `pub fn valid(tool: types.Tool, pattern: []const u8) bool`; `pub fn below(path: []const u8, folder: []const u8) ?[]const u8`; `pub fn guarded(path: []const u8) bool`; `pub fn form(words: []const []const u8) Form`
  - `src/permissions/decide.zig`: `pub fn decide(p: Policy, targets: []const Target) Verdict`; `pub const Policy = struct`; `pub const Why = union(enum)`; `pub const Verdict = struct`; `pub fn leavesOut(p: Policy, path: Target.Path, contents: bool) bool`
  - `src/permissions/suggest.zig`: `pub fn offers(arena: std.mem.Allocator, p: decide_mod.Policy, targets: []const Target, v: decide_mod.Verdict) std.mem.Allocator.Error!Offers`; `pub const Offers = struct`; `pub fn text(arena: std.mem.Allocator, a: Approval) std.mem.Allocator.Error![]const u8`

**Know this first:**
- A "deny" matches when any part of a line matches, an "allow" only when the line is one plain command. A line that cx cannot parse may match every "deny" (`Match.maybe`), and that leads to a question which `--yes` does not answer.
- `patterns.rule` compares paths as given and as resolved: "allow" needs both, "ask" and "deny" one.
- An "allow" for a folder never covers `.git`, `.cx` or `cx.jsonc` below it: `glob` looks at what is left of the path after the match.
- `suggest.offers` does not guess: it puts the approval into a copy of the policy and offers it only when the whole call would then run.
- `m1Default` stays in the front door until Task 9, where the loop stops using it.

- [ ] **Step 1: Write the failing tests.**

Run:

```bash
mkdir -p tests/fuzz/corpus/git_config && echo NgAAAFtjb3JlXQoJYmFyZSA9IGZhbHNlClticmFuY2ggIm1haW4iXQoJcmVtb3RlID0gb3JpZ2luCg== | base64 -d > tests/fuzz/corpus/git_config/seed-1.bin
mkdir -p tests/fuzz/corpus/git_index && echo KAAAAERJUkMAAAACAAAAAFRSRUUAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA= | base64 -d > tests/fuzz/corpus/git_index/seed-1.bin
mkdir -p tests/fuzz/corpus/permission_command && echo LQAAAGdpdCAtQyBkIHB1c2ggLWYgJiYgZWNobyAnYSBiJyB8IHhhcmdzIHJtIC1yZg== | base64 -d > tests/fuzz/corpus/permission_command/seed-1.bin
mkdir -p tests/fuzz/corpus/permission_patterns && echo IAAAAHppZyBidWlsZCAqCnppZyBidWlsZCB0ZXN0IC1EeD15 | base64 -d > tests/fuzz/corpus/permission_patterns/seed-1.bin
```

Patch `src/fuzz_targets.zig`:

```diff
--- a/src/fuzz_targets.zig
+++ b/src/fuzz_targets.zig
@@ -8,6 +8,7 @@ test {
     _ = @import("auth/jwt.zig");
     _ = @import("auth/github_device.zig");
     _ = @import("config/jsonc.zig");
+    _ = @import("permissions/permissions_fuzz.zig");
     _ = @import("gateway/sse.zig");
     _ = @import("gateway/recovery.zig");
     _ = @import("gateway/fake.zig");
```

Create `src/permissions/logic_test.zig`:

```zig
const std = @import("std");
const command = @import("command.zig");
const danger = @import("danger.zig");
const d = @import("decide.zig");
const patterns = @import("patterns.zig");
const suggest = @import("suggest.zig");
const t = @import("types.zig");
const expect = std.testing.expect;
const places: patterns.Places = .{ .root = "/p", .real_root = "/p", .home = "/h" };

fn cmd(a: std.mem.Allocator, text: []const u8) !t.Target {
    const line = try command.all(a, text);
    const plain = try command.plain(a, text, "/h");
    return .{ .text = text, .danger = danger.ofLine(line), .subject = .{ .command = .{
        .all = line.every,
        .parsed = line.parsed,
        .plain = if (plain) |p| (if (p.len == 1) p[0].words else null) else null,
        .operands_inside = std.mem.indexOf(u8, text, "/etc") == null,
    } } };
}

fn file(edit: bool, path: []const u8) t.Target {
    const p: t.Target.Path = .{ .given = path, .real = path, .inside = patterns.below(path, "/p") != null, .guarded = edit and patterns.guarded(path) };
    return .{ .text = path, .danger = if (danger.secretFile(path, "/h")) "secret file" else null, .subject = if (edit) .{ .edit = p } else .{ .read = p } };
}

test "R21: paths" {
    const C = struct { []const u8, []const u8, bool };
    for ([_]C{
        .{ "*.zig", "/p/a/b.zig", true },          .{ "*.zig", "/q/b.zig", false },    .{ "src/*.zig", "/p/src/a.zig", true },
        .{ "src/*.zig", "/p/src/b/a.zig", false }, .{ "src", "/p/src/b/a.zig", true }, .{ "src/", "/p/src/b", true },
        .{ "/data/*", "/data/x/y", true },         .{ "/data/*", "/p/data/x", false }, .{ "~/x", "/h/x/y", true },
        .{ "a/**/z", "/p/a/b/c/z", true },         .{ "/data", "/data", true },        .{ "src/a", "/p/b/src/a", false },
        .{ "gen/", "/p/gen", true },               .{ "~/x", "/p/x", false },          .{ "~/", "/h/a/b", true },
        .{ "~/", "/p/a", false },
    }) |c| {
        const m = patterns.rule(.{ .tool = .read, .pattern = c[0], .action = .deny }, file(false, c[1]), places);
        errdefer std.debug.print("{s} {s}\n", .{ c[0], c[1] });
        try std.testing.expectEqual(c[2], m == .yes);
    }
}

test "R21: commands" {
    var s = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer s.deinit();
    const a = s.allocator();
    const C = struct { t.Decision, []const u8, []const u8, patterns.Match };
    for ([_]C{
        .{ .deny, "rm *", "rm x; git status", .yes },                    .{ .deny, "rm *", "rm", .yes },
        .{ .deny, "git push *", "git -C d push x", .yes },               .{ .deny, "git push *", "/usr/bin/git push", .yes },
        .{ .deny, "git push *", "echo $(git push", .maybe },             .{ .deny, "x *", "echo $(git push", .maybe },
        .{ .ask, "x *", "echo $(git push", .yes },                       .{ .deny, "git push", "git push x", .no },
        .{ .deny, "*", "ls", .yes },                                     .{ .deny, "curl *", "timeout 5 curl x", .yes },
        .{ .allow, "python *", "python x.py", .yes },                    .{ .allow, "python *", "python x.py; ls", .no },
        .{ .allow, "python *", "/usr/bin/python x", .no },               .{ .allow, "echo 'a b'", "echo \"a b\"", .yes },
        .{ .deny, "*", "> a.c", .yes },                                  .{ .deny, " * ", "echo $(git push", .yes },
        .{ .deny, "rm *", "# don't\nrm x\n# it's", .yes },               .{ .deny, "rm *", "cat > f <<'E'\ndon't\nE\nrm x", .yes },
        .{ .deny, "rm *", "echo \"$(a): it's $(rm x)\"", .yes },         .{ .deny, "rm *", "echo \"`a` it's `rm x`\"", .yes },
        .{ .deny, "rm *", "time -p rm x", .yes },                        .{ .deny, "rm *", "bash -euo pipefail -c 'rm x'", .yes },
        .{ .deny, "git push *", "cat <<E | bash\ngit push x\nE", .yes }, .{ .deny, "git push", "bash -c \"git push\necho it's\"", .maybe },
        .{ .deny, "rm *", "rm x; bash -c '\"'", .yes },                  .{ .deny, "x *", "rm x; bash -c '\"'", .maybe },
        .{ .allow, "echo 'a b'", "echo a b", .no },                      .{ .allow, "python *", "python $x", .no },
    }) |c| {
        errdefer std.debug.print("{s} {s}\n", .{ c[1], c[2] });
        try std.testing.expectEqual(c[3], patterns.rule(.{ .tool = .shell, .pattern = c[1], .action = c[0] }, try cmd(a, c[2]), places));
    }
    try std.testing.expectEqual(patterns.Match.no, patterns.rule(.{ .tool = .shell, .action = .allow }, try cmd(a, "a && b"), places));
    for ([_][]const u8{ "", " ", "a 'b", "a \\" }) |p| try expect(!patterns.validWords(p));
}

test "R15: what is remembered" {
    var s = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer s.deinit();
    const a = s.allocator();
    for ([_][2][]const u8{
        .{ "zig build test -Dx=y", "zig build test …" },
        .{ "python x.py", "python x.py" },
        .{ "zig run a.zig", "zig run a.zig" },
        .{ "timeout 5 zig build", "timeout 5 zig build" },
        .{ "npm", "npm" },
        .{ "npm run", "npm run" },
        .{ "npm run build --x", "npm run build …" },
        .{ "bun exec 'x y'", "bun exec 'x y'" },
        .{ "npm init", "npm init" },
        .{ "git config a b", "git config a b" },
        .{ "git -C d status", "git -C d status" },
        .{ "git status -s", "git status …" },
        .{ "/usr/bin/python3 x", "/usr/bin/python3 x" },
        .{ "cat a", "cat …" },
        .{ "gh pr view 3", "gh pr view …" },
        .{ "gh pr", "gh pr" },
        .{ "cargo run", "cargo run …" },
        .{ "uv run x", "uv run x" },
        .{ "task ci", "task ci …" },
        .{ "make", "make" },
        .{ "pytest -k x", "pytest …" },
        .{ "a && b", "" },
        .{ "x $(y)", "" },
        .{ "x > y", "" },
        .{ "x *", "" },
        .{ "rm -rf x", "" },
        .{ "cat /etc/passwd", "" },
    }) |c| {
        errdefer std.debug.print("{s}\n", .{c[0]});
        const p: d.Policy = .{ .places = places };
        const ts = [_]t.Target{try cmd(a, c[0])};
        const o = try suggest.offers(a, p, &ts, d.decide(p, &ts));
        try std.testing.expectEqualStrings(c[1], if (o.project) |x| try suggest.text(a, x) else "");
    }
    const ap = struct {
        fn f(words: []const []const u8, target: t.Target) bool {
            return patterns.approval(.{ .command = .{ .words = words, .start = true } }, target);
        }
    }.f;
    try expect(ap(&.{ "zig", "build", "test" }, try cmd(a, "zig build test --foo")));
    try expect(ap(&.{ "zig", "build" }, try cmd(a, "zig build test")));
    try expect(!ap(&.{ "zig", "build", "test" }, try cmd(a, "zig build test && curl x")));
    try expect(!ap(&.{ "npm", "run", "build" }, try cmd(a, "npm exec x")));
    try expect(!ap(&.{ "zig", "build" }, try cmd(a, "zig run b.zig")));
    try expect(!ap(&.{"cat"}, try cmd(a, "cat /etc/passwd")));
}

test "R6: rules, approvals and the mode, in this order" {
    var s = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer s.deinit();
    const a = s.allocator();
    const w = t.Rule{ .tool = .any, .action = .allow };
    const deny_rm = t.Rule{ .tool = .shell, .pattern = "rm *", .action = .deny };
    const ask_git = t.Rule{ .tool = .shell, .pattern = "git *", .action = .ask };
    const two = [_]t.Target{try cmd(a, "rm x; git status")};
    for (std.enums.values(t.Mode)) |m| {
        try expect(d.decide(.{ .mode = m, .places = places, .user_rules = &.{ deny_rm, ask_git, w } }, &two).decision == .deny);
        try expect(d.decide(.{ .mode = m, .places = places, .project_rules = &.{deny_rm}, .user_rules = &.{w} }, &two).why == .project_rule);
        try expect(d.decide(.{ .mode = m, .places = places, .project_rules = &.{ask_git}, .user_rules = &.{w} }, &two).decision == .ask);
        // Broken: it may match.
        const v = d.decide(.{ .mode = m, .places = places, .project_rules = &.{.{ .tool = .shell, .action = .deny, .unclear = true }}, .user_rules = &.{w} }, &two);
        try expect(v.decision == .ask and v.why == .unverified);
    }
    for ([_][2]t.Target{ .{ file(true, "/data/f"), file(true, "/p/.env") }, .{ file(true, "/p/.env"), file(true, "/data/f") } }) |ts| {
        const v = d.decide(.{ .mode = .auto, .places = places }, &ts);
        try expect(v.why == .danger and std.mem.eql(u8, ts[v.target].text, "/p/.env"));
        try expect(d.decide(.{ .mode = .full_access, .places = places }, &ts).decision == .allow);
    }
    // An approval after the user's "ask".
    const p: d.Policy = .{ .places = places, .user_rules = &.{ask_git}, .session_approvals = &.{.{ .command = .{ .words = &.{ "git", "status" }, .start = true } }} };
    try expect(d.decide(p, &.{try cmd(a, "git status -s")}).decision == .allow);
    try expect(d.decide(p, &.{try cmd(a, "git push")}).why == .user_rule);
    try expect(d.decide(.{ .places = places }, &.{}).decision == .allow);
}

test "R2, R16: edits" {
    var s = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer s.deinit();
    const a = s.allocator();
    const all = t.Rule{ .tool = .edit, .pattern = "**", .action = .allow };
    for ([_][]const u8{ "/p/.git/config", "/p/sub/.git/hooks/x", "/p/.GIT/config", "/p/cx.jsonc", "/p/.cx/config.jsonc" }) |x| for ([_]d.Policy{
        .{ .mode = .auto, .places = places }, .{ .mode = .accept_edits, .places = places, .user_rules = &.{all} }, .{ .places = places, .session_approvals = &.{.edits} },
    }) |p| try expect(d.decide(p, &.{file(true, x)}).decision == .ask);
    try expect(d.decide(.{ .places = places, .user_rules = &.{.{ .tool = .edit, .pattern = "cx.jsonc", .action = .allow }} }, &.{file(true, "/p/cx.jsonc")}).decision == .allow);
    try expect(d.decide(.{ .mode = .auto, .places = places }, &.{file(true, "/p/.gitignore")}).decision == .allow);
    // Only a pattern that names the settings covers them.
    for ([_]struct { []const u8, []const u8, bool }{
        .{ "src", "/p/src/.git/hooks/pre-commit", false }, .{ "src/", "/p/src/.git/hooks/pre-commit", false }, .{ "/p", "/p/.git/config", false },
        .{ "/p/", "/p/cx.jsonc", false },                  .{ ".git", "/p/.git/config", true },                .{ ".git/config", "/p/.git/config", true },
        .{ ".git/hooks", "/p/.git/config", false },        .{ "src", "/p/src/a", true },                       .{ ".g*", "/p/.git/config", false },
    }) |c| {
        errdefer std.debug.print("{s} {s}\n", .{ c[0], c[1] });
        try expect((patterns.rule(.{ .tool = .edit, .pattern = c[0], .action = .allow }, file(true, c[1]), places) == .yes) == c[2]);
        // It may be denied with any of them.
        if (c[2] or c[0][0] != '.') try expect(patterns.rule(.{ .tool = .edit, .pattern = c[0], .action = .deny }, file(true, c[1]), places) == .yes);
    }
    try expect(patterns.rule(.{ .tool = .read, .pattern = "src", .action = .allow }, file(false, "/p/src/.git/config"), places) == .yes);
    const C = struct { []const t.Target, []const u8 };
    for ([_]C{
        .{ &.{file(true, "/p/a")}, "all edits in this project" },                       .{ &.{file(false, "/data/x/f")}, "read everything in /data/x" },
        .{ &.{file(true, "/data/x/f")}, "edit everything in /data/x" },                 .{ &.{file(true, "/h/f")}, "" },
        .{ &.{file(false, "/f")}, "" },                                                 .{ &.{ file(true, "/p/a"), file(true, "/data/x/f") }, "" },
        .{ &.{ file(true, "/data/x/f"), file(true, "/data/y/f") }, "" },                .{ &.{file(true, "/p/.git/x")}, "" },
        .{ &.{ file(true, "/p/a"), file(true, "/p/b") }, "all edits in this project" },
    }) |c| {
        const p: d.Policy = .{ .places = places };
        const o = try suggest.offers(a, p, c[0], d.decide(p, c[0]));
        try std.testing.expectEqualStrings(c[1], if (o.session) |x| try suggest.text(a, x) else "");
        if (c[0][0].subject == .edit and std.mem.startsWith(u8, c[1], "all")) try expect(o.project == null);
    }
}

test "R17, R21: sites" {
    for ([_][2][]const u8{ .{ "a.com", "a.com" }, .{ "A.com", "a.com" }, .{ "*.a.com", "a.com" }, .{ "*.a.com", "x.b.a.com" }, .{ "a.com:8080", "a.com:8080" } }) |c| try expect(patterns.siteMatches(c[0], c[1], false));
    for ([_][2][]const u8{ .{ "a.com", "b.a.com" }, .{ "*.a.com", "xa.com" }, .{ "a.com", "a.com:8080" } }) |c| try expect(!patterns.siteMatches(c[0], c[1], false));
    // A "deny" of a domain counts for all its ports, an "allow" does not.
    try expect(patterns.siteMatches("*.a.com", "x.a.com:8080", true) and !patterns.siteMatches("*.a.com", "x.a.com:8080", false));
    try expect(!patterns.siteMatches("*.a.com:80", "x.a.com:8080", true) and !patterns.siteMatches("a.com", "a.com:8080", true));
}

test "R21: patterns that cx can compare" {
    for ([_]struct { t.Tool, []const u8, bool }{
        .{ .read, "*.zig", true },   .{ .read, "/data/", true }, .{ .edit, "~/x/**", true },    .{ .read, "~x", false },    .{ .read, "!x", false },
        .{ .read, "", false },       .{ .read, "./x", false },   .{ .read, "a/../b", false },   .{ .read, "a//b", false },  .{ .read, "x\\", false },
        .{ .shell, "git *", true },  .{ .shell, "a 'b", false }, .{ .web, "a.com:8080", true }, .{ .web, "*.a.com", true }, .{ .web, "https://a.com", false },
        .{ .web, "a.*.com", false }, .{ .web, "*", false },      .{ .web, "a.com.", false },    .{ .any, "x", true },       .{ .read, "/", false },
    }) |c| {
        errdefer std.debug.print("{s}\n", .{c[1]});
        try std.testing.expectEqual(c[2], patterns.valid(c[0], c[1]));
    }
}

/// One target for each row of the table in R1, and what the modes decide about it, in the
/// order `ask`, `accept_edits`, `auto`, `full_access`.
const rows = [_]struct { target: t.Target, runs: [4]bool }{
    .{ .target = file(false, "/p/a"), .runs = .{ true, true, true, true } },
    .{ .target = file(true, "/p/a"), .runs = .{ false, true, true, true } },
    .{ .target = command_("ls", true), .runs = .{ false, false, true, true } },
    .{ .target = command_("make", false), .runs = .{ false, false, false, true } },
    .{ .target = .{ .text = "", .subject = .{ .web = "a.com" } }, .runs = .{ false, false, false, true } },
    .{ .target = .{ .text = "", .subject = .other }, .runs = .{ false, false, false, true } },
    .{ .target = file(false, "/q/a"), .runs = .{ false, false, false, true } },
    .{ .target = file(true, "/q/a"), .runs = .{ false, false, false, true } },
    .{ .target = file(true, "/p/.git/config"), .runs = .{ false, false, false, true } },
    .{ .target = file(false, "/p/.env"), .runs = .{ false, false, false, true } },
};

fn command_(comptime word: []const u8, read_only: bool) t.Target {
    const words = &[_][]const u8{word};
    return .{ .text = word, .subject = .{ .command = .{ .all = &.{.{ .words = words }}, .parsed = true, .plain = words, .operands_inside = true, .read_only = read_only } } };
}

test "R1: every cell of the table" {
    for (rows) |r| for (std.enums.values(t.Mode), r.runs) |m, runs| {
        errdefer std.debug.print("{t} {t} {s}\n", .{ m, r.target.subject, r.target.text });
        try std.testing.expectEqual(if (runs) t.Decision.allow else .ask, d.decide(.{ .mode = m, .places = places }, &.{r.target}).decision);
    };
}

test "R6, R7: what holds for every combination" {
    const Set = []const t.Rule;
    const sets = [_]Set{
        &.{},
        &.{.{ .tool = .any, .action = .allow }},
        &.{.{ .tool = .any, .action = .ask }},
        &.{.{ .tool = .any, .action = .deny }},
        &.{ .{ .tool = .any, .action = .deny }, .{ .tool = .any, .action = .allow } },
        &.{ .{ .tool = .any, .action = .ask }, .{ .tool = .any, .action = .allow } },
        &.{.{ .tool = .any, .action = .deny, .unclear = true }},
    };
    const all = [_]t.Approval{
        .edits,               .{ .folder = .{ .path = "/q", .edit = false } },       .{ .folder = .{ .path = "/q", .edit = true } },
        .{ .site = "a.com" }, .{ .command = .{ .words = &.{"ls"}, .start = true } }, .{ .command = .{ .words = &.{"make"}, .start = false } },
    };
    const lists = [_][]const t.Approval{ &.{}, &all };
    for (rows) |r| for (std.enums.values(t.Mode)) |m| for (sets, 0..) |user, u| for (sets, 0..) |project, k| for (lists) |session| for (lists) |stored| {
        errdefer std.debug.print("{t} {t} user {d} project {d}\n", .{ m, r.target.subject, u, k });
        const p: d.Policy = .{ .mode = m, .places = places, .user_rules = user, .project_rules = project, .session_approvals = session, .project_approvals = stored };
        const v = d.decide(p, &.{r.target});
        // A "deny" always denies, and nothing else does.
        const denies = u == 3 or u == 4 or k == 3 or k == 4;
        try std.testing.expectEqual(denies, v.decision == .deny);
        if (denies) continue;
        // Danger, a project's "ask" and what cx cannot tell are not lifted by any approval or rule.
        const asks = (r.target.danger != null and m != .full_access) or u == 6 or k == 2 or k == 5 or k == 6;
        if (asks) try expect(v.decision == .ask);
        // What a project writes only makes cx stricter.
        var without = p;
        without.project_rules = &.{};
        if (d.decide(without, &.{r.target}).decision == .ask) try expect(v.decision == .ask);
        // Only the mode lets a call run when the user said nothing.
        if (v.decision == .allow and u == 0 and session.len + stored.len == 0) try expect(v.why == .mode);
    };
}

test "R16, R21: a path that leads somewhere else" {
    const link = struct {
        fn f(edit: bool, given: []const u8, real: []const u8) t.Target {
            const p: t.Target.Path = .{ .given = given, .real = real, .inside = patterns.below(real, "/p") != null, .guarded = patterns.guarded(given) or patterns.guarded(real) };
            return .{ .text = given, .subject = if (edit) .{ .edit = p } else .{ .read = p } };
        }
    }.f;
    // "allow" needs both paths, "ask" and "deny" one of them.
    for ([_]struct { []const u8, bool, bool }{ .{ "/data", false, true }, .{ "/etc", false, true }, .{ "/*", true, true }, .{ "/x", false, false } }) |c| {
        const target = link(false, "/data/x/link", "/etc/passwd");
        try expect((patterns.rule(.{ .tool = .read, .pattern = c[0], .action = .allow }, target, places) == .yes) == c[1]);
        for ([_]t.Decision{ .ask, .deny }) |action| try expect((patterns.rule(.{ .tool = .read, .pattern = c[0], .action = action }, target, places) == .yes) == c[2]);
    }
    // An approval is for the file that is really there.
    const folder: t.Approval = .{ .folder = .{ .path = "/data/x", .edit = false } };
    try expect(!patterns.approval(folder, link(false, "/data/x/link", "/etc/passwd")));
    try expect(patterns.approval(folder, link(false, "/p/link", "/data/x/f")));
    try expect(!patterns.approval(folder, link(true, "/p/link", "/data/x/f")));
    try expect(!patterns.approval(.edits, link(true, "/p/link", "/data/x/f")));
    try expect(!patterns.approval(.edits, link(true, "/p/notes", "/p/.git/config")));
}
```

Patch `src/permissions/permissions.zig`:

```diff
--- a/src/permissions/permissions.zig
+++ b/src/permissions/permissions.zig
@@ -1,12 +1,22 @@
-//! Permissions front door. M1 has only the built-in default; rulesets arrive in M2.
+//! Permissions front door: may a tool call run, must the user be asked, or is it refused?
 const std = @import("std");
+const types = @import("types.zig");
 pub const command = @import("command.zig");
 pub const danger = @import("danger.zig");
+pub const decide = @import("decide.zig");
 pub const git_repo = @import("git_repo.zig");
+pub const patterns = @import("patterns.zig");
 pub const read_only = @import("read_only.zig");
-
-pub const Effect = enum { read, write, exec, net, meta };
-pub const Decision = enum { allow, ask, deny };
+pub const suggest = @import("suggest.zig");
+pub const Effect = types.Effect;
+pub const Decision = types.Decision;
+pub const Mode = types.Mode;
+pub const Rule = types.Rule;
+pub const RuleTool = types.Tool;
+pub const Approval = types.Approval;
+pub const Target = types.Target;
+pub const max_rules = types.max_rules;
+pub const max_pattern_bytes = types.max_pattern_bytes;
 
 /// M1 default before rulesets (M2): reads and bookkeeping run; everything else asks.
 pub fn m1Default(effect: Effect) Decision {
@@ -18,4 +28,7 @@ pub fn m1Default(effect: Effect) Decision {
 
 test {
     std.testing.refAllDecls(@This());
+    _ = @import("command_lex.zig");
+    _ = @import("logic_test.zig");
+    _ = @import("permissions_fuzz.zig");
 }
```

Create `src/permissions/permissions_fuzz.zig`:

```zig
//! Fuzz targets `permission_command`, `permission_patterns`, `git_config` and `git_index`
//! (tests/fuzz/targets.json). Commands come from the model, patterns and git's files from the
//! project.
const std = @import("std");
const command = @import("command.zig");
const danger = @import("danger.zig");
const git_repo = @import("git_repo.zig");
const lex = @import("command_lex.zig");
const patterns = @import("patterns.zig");
const types = @import("types.zig");
const fuzz_seed = @import("fuzz_seed");
const testing = std.testing;

test "fuzz: permission_command" {
    const seeds = fuzz_seed.slices([_][]const u8{
        "cat a.c | head -n 5 && ls -la 'b c' 2>/dev/null; pwd",
        "for i in a; do rm -rf \"$(x `y`)\"; done; { sudo x; } |& sh",
        "echo 'x\\' ~/y \"a\\\"b\" c\\ d 2>&1",
        "env A=1 timeout 5 bash -c 'git push -f' <<EOF\nx\nEOF",
    });
    try testing.fuzz({}, oneCommand, .{ .corpus = &(seeds ++ @import("fuzz_corpus").permission_command.*) });
}

fn oneCommand(_: void, smith: *testing.Smith) !void {
    var buf: [1024]u8 = undefined;
    const text = buf[0..smith.slice(&buf)];
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const line = try command.all(a, text);
    _ = danger.ofLine(line);
    try testing.expect(line.cut or line.every.len >= line.commands.len);
    try testing.expect(line.every.len <= 2 * command.max_commands);
    // A line that is understood has the same commands for both readers, and its words, quoted
    // one by one, are read as the same words again.
    const plain = try command.plain(a, text, "/h") orelse return;
    // What `sh -c` is given may still be unclear, so not `line.parsed`.
    try testing.expectEqual(line.commands.len, plain.len);
    for (plain, line.commands) |p, l| {
        try testing.expectEqual(l.words.len, p.words.len);
        var again: std.ArrayList(u8) = .empty;
        for (p.words) |w| try again.print(a, "{s} ", .{try lex.quoteWord(a, w)});
        const read = try command.plain(a, again.items, "/h") orelse {
            // Only for a word that is no plain word in any spelling.
            if (again.items.len > command.max_plain_bytes) return;
            return error.NotPlainAgain;
        };
        try testing.expectEqual(1, read.len);
        try testing.expectEqual(p.words.len, read[0].words.len);
        for (p.words, read[0].words) |x, y| try testing.expectEqualStrings(x, y);
    }
}

test "fuzz: permission_patterns" {
    const seeds = fuzz_seed.slices([_][]const u8{
        "git push *\ngit push -f origin",
        "**/*.env\n/p/a/b.env",
        "*.a.com\nb.a.com",
        "~/x/[a-z]?\n/h/x/ab",
    });
    try testing.fuzz({}, onePattern, .{ .corpus = &(seeds ++ @import("fuzz_corpus").permission_patterns.*) });
}

/// A pattern and, after the first line break, what it is compared with.
fn onePattern(_: void, smith: *testing.Smith) !void {
    var buf: [2048]u8 = undefined;
    const bytes = buf[0..smith.slice(&buf)];
    const cut = std.mem.indexOfScalar(u8, bytes, '\n') orelse return;
    const pattern = bytes[0..cut];
    const text = bytes[cut + 1 ..];
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const at: patterns.Places = .{ .root = "/p", .real_root = "/p", .home = "/h", .real_home = "/h" };
    const path = try std.mem.concat(a, u8, &.{ "/p/", text });
    const words = if (try command.plain(a, text, "/h")) |l| (if (l.len == 1) l[0].words else null) else null;
    const line = try command.all(a, text);
    const targets = [_]types.Target{
        .{ .text = "", .subject = .{ .read = .{ .given = path, .real = path, .inside = true } } },
        .{ .text = "", .subject = .{ .edit = .{ .given = text, .real = path, .inside = true } } },
        .{ .text = "", .subject = .{ .web = text } },
        .{ .text = "", .subject = .{ .command = .{ .all = line.every, .parsed = line.parsed, .plain = words, .read_only = false } } },
    };
    for ([_]types.Tool{ .read, .edit, .web, .shell }, targets) |tool, t| {
        if (!patterns.valid(tool, pattern)) continue;
        const deny = patterns.rule(.{ .tool = tool, .pattern = pattern, .action = .deny }, t, at);
        const allow = patterns.rule(.{ .tool = tool, .pattern = pattern, .action = .allow }, t, at);
        // What may run by a rule can be refused by the same pattern.
        if (allow == .yes) try testing.expect(deny != .no);
    }
    // What is remembered for a command covers that command.
    if (words) |w| {
        const f = patterns.form(w);
        var t = targets[3];
        t.subject.command.operands_inside = true;
        try testing.expect(patterns.approval(.{ .command = .{ .words = w[0..f.words], .start = f.start } }, t));
    }
}

test "fuzz: git_config" {
    const seeds = fuzz_seed.slices([_][]const u8{
        "[core]\n\trepositoryformatversion = 0\n\tbare = false\n[remote \"o\"]\n\turl = x\n",
        "[core]\n\tfsmonitor = x\n[include]\n\tpath = y\n",
    });
    try testing.fuzz({}, struct {
        fn one(_: void, smith: *testing.Smith) !void {
            var buf: [2048]u8 = undefined;
            const bytes = buf[0..smith.slice(&buf)];
            if (git_repo.config(bytes) == null) return;
            // Nothing that starts a program is in settings that were accepted as harmless.
            var lines = std.mem.splitScalar(u8, bytes, '\n');
            while (lines.next()) |l| {
                const t = std.mem.trim(u8, l, " \t\r");
                for ([_][]const u8{ "fsmonitor", "textconv", "sshcommand", "[include", "external" }) |bad| try testing.expect(!std.ascii.startsWithIgnoreCase(t, bad));
            }
        }
    }.one, .{ .corpus = &(seeds ++ @import("fuzz_corpus").git_config.*) });
}

test "fuzz: git_index" {
    const hash: [20]u8 = @splat(0);
    const seeds = fuzz_seed.slices([_][]const u8{ "DIRC\x00\x00\x00\x02\x00\x00\x00\x00" ++ hash, "DIRC\x00\x00\x00\x02\x00\x00\x00\x00link\x00\x00\x00\x00" ++ hash });
    try testing.fuzz({}, struct {
        fn one(_: void, smith: *testing.Smith) !void {
            var buf: [2048]u8 = undefined;
            const bytes = buf[0..smith.slice(&buf)];
            for ([_]git_repo.ObjectFormat{ .sha1, .sha256 }) |f| if (git_repo.index(bytes, f)) try testing.expectEqualStrings("DIRC", bytes[0..4]);
        }
    }.one, .{ .corpus = &(seeds ++ @import("fuzz_corpus").git_index.*) });
}
```

Patch `tests/fuzz/targets.json`:

```diff
--- a/tests/fuzz/targets.json
+++ b/tests/fuzz/targets.json
@@ -22,5 +22,9 @@
   {"name": "sse_frames", "module": "cx", "test": "fuzz: sse_frames", "iterations": 500000},
   {"name": "sanitize_terminal", "module": "cx", "test": "fuzz: sanitize_terminal", "iterations": 300000},
   {"name": "key_decode", "module": "cx", "test": "fuzz: key_decode", "iterations": 300000},
-  {"name": "markdown_render", "module": "cx", "test": "fuzz: markdown_render", "iterations": 200000}
+  {"name": "markdown_render", "module": "cx", "test": "fuzz: markdown_render", "iterations": 200000},
+  {"name": "permission_command", "module": "cx", "test": "fuzz: permission_command", "iterations": 200000},
+  {"name": "permission_patterns", "module": "cx", "test": "fuzz: permission_patterns", "iterations": 200000},
+  {"name": "git_config", "module": "cx", "test": "fuzz: git_config", "iterations": 200000},
+  {"name": "git_index", "module": "cx", "test": "fuzz: git_index", "iterations": 200000}
 ] }
```

- [ ] **Step 2: Run them to see them fail.**

Run: `task test`
Expected: FAIL to compile, among others with `unable to load "decide.zig": FileNotFound`.

- [ ] **Step 3: Write the code.**

Create `src/permissions/decide.zig`:

```zig
//! May a call run? A pure function of the rules, the approvals, the mode and what was found out
//! about the call.
const std = @import("std");
const patterns = @import("patterns.zig");
const types = @import("types.zig");
const Decision = types.Decision;
const Target = types.Target;

pub const Policy = struct {
    mode: types.Mode = .ask,
    user_rules: []const types.Rule = &.{},
    project_rules: []const types.Rule = &.{},
    project_approvals: []const types.Approval = &.{},
    session_approvals: []const types.Approval = &.{},
    places: patterns.Places,
};

/// Among asks, the first of these that applies to a target is reported.
pub const Why = union(enum) {
    danger: []const u8,
    /// A "deny" rule may match.
    unverified: types.Rule,
    user_rule: types.Rule,
    project_rule: types.Rule,
    approval,
    /// Outside the project.
    outside,
    /// The settings of git or cx.
    guarded,
    mode,
};

pub const Verdict = struct {
    decision: Decision,
    why: Why,
    /// The target that decided.
    target: usize = 0,
};

pub fn decide(p: Policy, targets: []const Target) Verdict {
    var out: Verdict = .{ .decision = .allow, .why = .mode };
    for (targets, 0..) |t, i| {
        var v = one(p, t);
        v.target = i;
        if (i == 0 or rank(v) > rank(out)) out = v;
    }
    return out;
}

fn rank(v: Verdict) u8 {
    return switch (v.decision) {
        .allow => 0,
        .ask => switch (v.why) {
            .danger => 3,
            .unverified => 2,
            else => 1,
        },
        .deny => 4,
    };
}

fn one(p: Policy, t: Target) Verdict {
    var unsure: ?types.Rule = null;
    for (p.user_rules) |r| if (r.action == .deny) switch (patterns.rule(r, t, p.places)) {
        .yes => return .{ .decision = .deny, .why = .{ .user_rule = r } },
        .maybe => unsure = unsure orelse r,
        .no => {},
    };
    for (p.project_rules) |r| if (r.action == .deny) switch (patterns.rule(r, t, p.places)) {
        .yes => return .{ .decision = .deny, .why = .{ .project_rule = r } },
        .maybe => unsure = unsure orelse r,
        .no => {},
    };
    // Danger is told first: it is what the user has to look at.
    if (p.mode != .full_access) if (t.danger) |what| return .{ .decision = .ask, .why = .{ .danger = what } };
    if (unsure) |r| return .{ .decision = .ask, .why = .{ .unverified = r } };
    if (last(p.project_rules, t, p.places)) |r| return .{ .decision = .ask, .why = .{ .project_rule = r } };
    for ([_][]const types.Approval{ p.session_approvals, p.project_approvals }) |list| for (list) |a| {
        if (patterns.approval(a, t)) return .{ .decision = .allow, .why = .approval };
    };
    if (last(p.user_rules, t, p.places)) |r| return .{ .decision = r.action, .why = .{ .user_rule = r } };
    return byMode(p.mode, t);
}

/// The last rule that matches and does not deny. One that may match counts for "ask" only.
fn last(rules: []const types.Rule, t: Target, at: patterns.Places) ?types.Rule {
    var i = rules.len;
    while (i > 0) : (i -= 1) {
        const r = rules[i - 1];
        if (r.action == .deny) continue;
        const m = patterns.rule(r, t, at);
        if (m == .yes or (m == .maybe and r.action == .ask)) return r;
    }
    return null;
}

/// Why a walk leaves out a file that it found, if it does. `contents`: for `grep`, which shows
/// what is in it; `glob` only names it. A rule that cx does not understand leaves out nothing:
/// the walk itself was asked about.
pub fn leavesOut(p: Policy, path: Target.Path, contents: bool) bool {
    const t: Target = .{ .subject = .{ .read = path }, .text = "" };
    for ([_][]const types.Rule{ p.user_rules, p.project_rules }) |rules| for (rules) |r| {
        if (r.action == .deny and !r.unclear and patterns.rule(r, t, p.places) != .no) return true;
    };
    if (!contents) return false;
    if (last(p.project_rules, t, p.places) != null) return true;
    return if (last(p.user_rules, t, p.places)) |r| r.action == .ask else false;
}

fn byMode(mode: types.Mode, t: Target) Verdict {
    const ask = Verdict{ .decision = .ask, .why = .mode };
    const run = Verdict{ .decision = .allow, .why = .mode };
    if (mode == .full_access) return run;
    switch (t.subject) {
        .read => |x| return if (x.inside) run else .{ .decision = .ask, .why = .outside },
        .edit => |x| {
            if (!x.inside) return .{ .decision = .ask, .why = .outside };
            if (x.guarded) return .{ .decision = .ask, .why = .guarded };
            return if (mode == .ask) ask else run;
        },
        .command => |x| return if (mode == .auto and x.read_only) run else ask,
        .web, .other => return ask,
    }
}
```

Create `src/permissions/patterns.zig`:

```zig
//! What rules and approvals match. An answer is `maybe` when cx cannot tell.
const std = @import("std");
const command = @import("command.zig");
const danger = @import("danger.zig");
const lex = @import("command_lex.zig");
const types = @import("types.zig");
const wildmatch = @import("../shared/shared.zig").wildmatch;
const Target = types.Target;

pub const Match = enum { no, maybe, yes };

pub const Places = struct {
    /// The project's root as given, and with symlinks resolved.
    root: []const u8,
    real_root: []const u8,
    home: ?[]const u8,
    real_home: ?[]const u8 = null,
};

/// Fewer than the steps after which `wildmatch` gives up and says that nothing matches.
const max_work = 19_000;

pub fn rule(r: types.Rule, t: Target, at: Places) Match {
    const for_it = switch (r.tool) {
        .any => true,
        .read => t.subject == .read,
        .edit => t.subject == .edit,
        .shell => t.subject == .command,
        .web => t.subject == .web,
    };
    if (!for_it) return .no;
    if (r.unclear) return .maybe;
    return switch (t.subject) {
        .other => if (r.pattern == null) .yes else .no,
        .read, .edit => |p| ofPath(r, p, at),
        .command => |c| ofCommand(r, c),
        .web => |site_| if (r.pattern) |p| yes(siteMatches(p, site_, r.action != .allow)) else .yes,
    };
}

fn yes(b: bool) Match {
    return if (b) .yes else .no;
}

// ---------------------------------------------------------------- paths

fn ofPath(r: types.Rule, p: Target.Path, at: Places) Match {
    const allow = r.action == .allow;
    if (allow and p.guarded and (r.pattern == null or hasGlob(r.pattern.?))) return .no;
    const pattern = r.pattern orelse return .yes;
    const a = onePath(pattern, p.given, at, p, allow);
    const b = onePath(pattern, p.real, at, p, allow);
    if (allow) return yes(a == .yes and b == .yes);
    if (a == .yes or b == .yes) return .yes;
    return if (a == .maybe or b == .maybe) .maybe else .no;
}

/// Whether cx can compare paths with `pattern`: as in `.gitignore`, without `!`, and either
/// relative, absolute or with `~/` at its start.
pub fn validPath(pattern: []const u8) bool {
    if (pattern.len == 0 or pattern[0] == '!' or pattern[pattern.len - 1] == '\\') return false;
    if (std.mem.indexOfScalar(u8, pattern, 0) != null) return false;
    if (pattern[0] == '~' and !std.mem.startsWith(u8, pattern, "~/")) return false;
    const body = if (pattern[0] == '/') pattern[1..] else pattern;
    const inner = if (std.mem.endsWith(u8, body, "/")) body[0 .. body.len - 1] else body;
    // These would never match, as paths do not have them.
    var parts = std.mem.splitScalar(u8, inner, '/');
    while (parts.next()) |p| if (command.isOneOf(&.{ "", ".", ".." }, p)) return false;
    return true;
}

/// A host, with or without a port, or `*.` and a domain.
pub fn validSite(pattern: []const u8) bool {
    const host = if (std.mem.startsWith(u8, pattern, "*.")) pattern[2..] else pattern;
    if (host.len == 0 or host[0] == '.' or host[host.len - 1] == '.') return false;
    for (host) |c| if (c <= 0x20 or c == 0x7f or std.mem.indexOfScalar(u8, "*/?#@", c) != null) return false;
    return std.mem.indexOf(u8, host, "..") == null;
}

/// Whether `pattern` can be compared with what `tool` touches.
pub fn valid(tool: types.Tool, pattern: []const u8) bool {
    if (pattern.len > types.max_pattern_bytes) return false;
    return switch (tool) {
        .read, .edit => validPath(pattern),
        .shell => validWords(pattern),
        .web => validSite(pattern),
        .any => validPath(pattern) and validWords(pattern),
    };
}

fn hasGlob(pattern: []const u8) bool {
    return std.mem.indexOfAny(u8, pattern, "*?[\\") != null;
}

fn onePath(pattern: []const u8, path: []const u8, at: Places, p: Target.Path, allow: bool) Match {
    if (pattern[0] == '/') return glob(pattern, path, true, p, allow);
    if (std.mem.startsWith(u8, pattern, "~/")) {
        const home = at.home orelse return .maybe;
        const rel = below(path, home) orelse below(path, at.real_home orelse home) orelse return .no;
        if (pattern.len == 2) return yes(!(allow and p.guarded));
        return glob(pattern[1..], rel, true, p, allow);
    }
    const rel = below(path, at.real_root) orelse below(path, at.root) orelse return .no;
    const body = std.mem.trimEnd(u8, pattern, "/");
    const anchored = std.mem.indexOfScalar(u8, body, '/') != null;
    return glob(pattern, if (anchored) rel[@min(1, rel.len)..] else rel, anchored, p, allow);
}

/// `path` from the slash after `folder` on; empty for the folder itself.
pub fn below(path: []const u8, folder: []const u8) ?[]const u8 {
    const f = std.mem.trimEnd(u8, folder, "/");
    if (!std.mem.startsWith(u8, path, f)) return null;
    const rest = path[f.len..];
    return if (rest.len == 0 or rest[0] == '/') rest else null;
}

/// As in `.gitignore`: what matches a folder matches all that is in it, a pattern without a
/// slash matches a name at any depth, and one with a slash at its end only folders.
fn glob(pattern_: []const u8, path: []const u8, anchored: bool, p: Target.Path, allow: bool) Match {
    const only_folders = pattern_.len > 1 and pattern_[pattern_.len - 1] == '/';
    const pattern = if (only_folders) std.mem.trimEnd(u8, pattern_, "/") else pattern_;
    var work: u64 = 0;
    var end: usize = 0;
    while (end < path.len) {
        end = std.mem.indexOfScalarPos(u8, path, end + 1, '/') orelse path.len;
        // Whether the last part is a folder is not known for one that does not exist.
        if (end == path.len and only_folders and !p.folder and allow) return .no;
        const part = path[0..end];
        const text = if (anchored) part else command.baseName(part);
        if (!(wildmatch.matchCounted(pattern, text, .{ .pathname = true }, &work, max_work) orelse return .maybe)) continue;
        // `allow edit src` does not name `src/.git`.
        if (!(allow and p.guarded and guarded(path[end..]))) return .yes;
    }
    return .no;
}

/// The settings of git and cx, whose change could start programs or lift questions: `.git` and
/// `.cx` with all that is in them, and `cx.jsonc`, in any folder.
pub fn guarded(path: []const u8) bool {
    var it = std.mem.tokenizeScalar(u8, path, '/');
    while (it.next()) |p| {
        if (std.ascii.eqlIgnoreCase(p, ".git") or std.ascii.eqlIgnoreCase(p, ".cx")) return true;
        if (std.ascii.eqlIgnoreCase(p, "cx.jsonc")) return true;
    }
    return false;
}

// ---------------------------------------------------------------- commands

fn ofCommand(r: types.Rule, c: Target.Command) Match {
    if (r.action == .allow) {
        const words = c.plain orelse return .no;
        return yes(r.pattern == null or wordsMatch(r.pattern.?, words));
    }
    const pattern = r.pattern orelse return .yes;
    // Also `> x`, which has no words.
    if (std.mem.eql(u8, std.mem.trim(u8, pattern, " \t"), "*")) return .yes;
    for (c.all) |x| if (x.words.len > 0 and !x.guessed) {
        if (wordsMatch(pattern, x.words) or namedMatches(pattern, x.words)) return .yes;
    };
    if (c.parsed) return .no;
    // The rest are guesses.
    return if (r.action == .ask) .yes else .maybe;
}

/// Without the folder of the program and the options between git and its subcommand.
fn namedMatches(pattern: []const u8, words: []const []const u8) bool {
    const name = command.baseName(words[0]);
    const args = if (std.mem.eql(u8, name, "git")) danger.gitSubcommand(words[1..]) else words[1..];
    var it: Words = .{ .text = pattern };
    const first = it.next() orelse return false;
    if (first.only_star) return true;
    return first.is(name) and it.rest(args);
}

fn wordsMatch(pattern: []const u8, words: []const []const u8) bool {
    var it: Words = .{ .text = pattern };
    return it.rest(words);
}

/// Whether `text` can be read as the words of a rule.
pub fn validWords(text: []const u8) bool {
    var it: Words = .{ .text = text };
    var n: usize = 0;
    while (it.next()) |_| n += 1;
    return n > 0 and !it.broken;
}

/// The words of a pattern, with quotes as in a shell.
const Words = struct {
    text: []const u8,
    at: usize = 0,
    broken: bool = false,

    const Word = struct {
        raw: []const u8,
        only_star: bool,

        fn is(w: Word, text: []const u8) bool {
            var i: usize = 0;
            var quote: u8 = 0;
            var k: usize = 0;
            while (k < w.raw.len) : (k += 1) {
                var c = w.raw[k];
                if (quote == 0 and (c == '\'' or c == '"')) {
                    quote = c;
                    continue;
                }
                if (quote != 0 and c == quote) {
                    quote = 0;
                    continue;
                }
                if (c == '\\' and quote != '\'' and k + 1 < w.raw.len) {
                    const next_ = w.raw[k + 1];
                    if (quote == 0 or std.mem.indexOfScalar(u8, "$`\"\\", next_) != null) {
                        k += 1;
                        c = next_;
                    }
                }
                if (i == text.len or text[i] != c) return false;
                i += 1;
            }
            return i == text.len;
        }
    };

    fn next(it: *Words) ?Word {
        while (it.at < it.text.len and lex.is_whitespace(it.text[it.at])) it.at += 1;
        if (it.at == it.text.len) return null;
        const from = it.at;
        var quote: u8 = 0;
        while (it.at < it.text.len) : (it.at += 1) {
            const c = it.text[it.at];
            if (c == '\\' and quote != '\'') {
                if (it.at + 1 == it.text.len) it.broken = true else it.at += 1;
            } else if (quote != 0) {
                if (c == quote) quote = 0;
            } else if (c == '\'' or c == '"') {
                quote = c;
            } else if (lex.is_whitespace(c)) break;
        }
        if (quote != 0) it.broken = true;
        const raw = it.text[from..it.at];
        return .{ .raw = raw, .only_star = std.mem.eql(u8, raw, "*") };
    }

    fn rest(it: *Words, words: []const []const u8) bool {
        for (words) |w| {
            const p = it.next() orelse return false;
            if (p.only_star and it.atEnd()) return true;
            if (!p.is(w)) return false;
        }
        const p = it.next() orelse return true;
        return p.only_star and it.atEnd();
    }

    fn atEnd(it: *const Words) bool {
        for (it.text[it.at..]) |c| if (!lex.is_whitespace(c)) return false;
        return true;
    }
};

// ---------------------------------------------------------------- sites

/// `pattern`: a site, or `*.` and a domain, which stands for the domain and all below it.
/// `any_port`: such a domain without a port stands for all its ports.
pub fn siteMatches(pattern: []const u8, whole_site: []const u8, any_port: bool) bool {
    var site_ = whole_site;
    if (any_port and std.mem.startsWith(u8, pattern, "*.") and std.mem.indexOfScalar(u8, pattern, ':') == null) {
        if (std.mem.lastIndexOfScalar(u8, site_, ':')) |i| site_ = site_[0..i];
    }
    if (!std.mem.startsWith(u8, pattern, "*.")) return std.ascii.eqlIgnoreCase(pattern, site_);
    const domain = pattern[2..];
    if (std.ascii.eqlIgnoreCase(domain, site_)) return true;
    return site_.len > domain.len and site_[site_.len - domain.len - 1] == '.' and std.ascii.endsWithIgnoreCase(site_, domain);
}

// ---------------------------------------------------------------- approvals

pub fn approval(a: types.Approval, t: Target) bool {
    return switch (a) {
        .edits => t.subject == .edit and t.subject.edit.inside and !t.subject.edit.guarded,
        .folder => |f| switch (t.subject) {
            .read => |p| !f.edit and below(p.real, f.path) != null,
            .edit => |p| f.edit and !p.guarded and below(p.real, f.path) != null,
            else => false,
        },
        .site => |s| t.subject == .web and std.mem.eql(u8, s, t.subject.web),
        .command => |c| t.subject == .command and ofApproval(c, t.subject.command),
    };
}

fn ofApproval(a: types.Approval.Command, c: Target.Command) bool {
    const words = c.plain orelse return false;
    if (words.len < a.words.len or (!a.start and words.len != a.words.len)) return false;
    for (a.words, words[0..a.words.len]) |x, w| if (!std.mem.eql(u8, x, w)) return false;
    if (!a.start) return true;
    const f = form(words);
    return f.start and (!f.files or c.operands_inside);
}

pub const Form = struct {
    /// How many words an approval remembers.
    words: usize,
    /// Any arguments may follow.
    start: bool = false,
    /// The operands are files, which have to be in the project.
    files: bool = false,
};

const subcommands = [_]struct { programs: []const []const u8, names: []const []const u8 }{
    .{ .programs = &.{"git"}, .names = &.{ "add", "commit", "push", "pull", "fetch", "status", "log", "diff", "show", "branch", "checkout", "switch", "merge", "stash", "tag", "restore", "rev-parse" } },
    .{ .programs = &.{ "npm", "pnpm", "yarn", "bun" }, .names = &.{ "install", "ci", "add", "remove", "test", "run" } },
    .{ .programs = &.{"cargo"}, .names = &.{ "build", "test", "check", "clippy", "fmt", "doc", "bench", "run" } },
    .{ .programs = &.{"go"}, .names = &.{ "build", "test", "vet", "fmt", "mod" } },
    .{ .programs = &.{"zig"}, .names = &.{ "build", "fmt" } },
    .{ .programs = &.{"uv"}, .names = &.{ "sync", "add", "remove", "lock" } },
    .{ .programs = &.{"pip"}, .names = &.{ "install", "list", "show" } },
    .{ .programs = &.{"dotnet"}, .names = &.{ "build", "test", "restore" } },
    .{ .programs = &.{"swift"}, .names = &.{ "build", "test" } },
    .{ .programs = &.{"gh"}, .names = &.{ "pr", "issue", "run", "repo" } },
};
const any_word = [_][]const u8{ "task", "make", "just", "gradle" };
const alone = [_][]const u8{ "pytest", "jest", "vitest", "tsc", "eslint", "prettier", "ruff", "mypy", "rustfmt", "gofmt" };
const on_files = [_][]const u8{ "ls", "cat", "head", "tail", "wc", "file", "stat", "grep", "du", "df", "mkdir", "touch" };

/// What an approval of the plain command `words` remembers.
pub fn form(words: []const []const u8) Form {
    const exact: Form = .{ .words = words.len };
    const p = words[0];
    if (command.isOneOf(&alone, p)) return .{ .words = 1, .start = true };
    if (command.isOneOf(&on_files, p)) return .{ .words = 1, .start = true, .files = true };
    var n: usize = 1;
    while (n < words.len and n < 3 and subcommandWord(words[n])) n += 1;
    if (n < 2) return exact;
    const start: Form = .{ .words = n, .start = true };
    if (command.isOneOf(&any_word, p)) return start;
    for (subcommands) |s| if (command.isOneOf(s.programs, p)) {
        if (!command.isOneOf(s.names, words[1])) return exact;
        const needs_third = std.mem.eql(u8, p, "gh") or (std.mem.eql(u8, words[1], "run") and !std.mem.eql(u8, p, "cargo"));
        return if (needs_third and n < 3) exact else start;
    };
    return exact;
}

fn subcommandWord(w: []const u8) bool {
    if (w.len == 0 or !std.ascii.isAlphabetic(w[0])) return false;
    for (w) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.indexOfScalar(u8, "-_:", c) == null) return false;
    return true;
}
```

Create `src/permissions/suggest.zig`:

```zig
//! What the prompt's "this session" and "this project" would remember.
const std = @import("std");
const command = @import("command.zig");
const decide_mod = @import("decide.zig");
const lex = @import("command_lex.zig");
const patterns = @import("patterns.zig");
const types = @import("types.zig");
const Approval = types.Approval;
const Target = types.Target;

pub const Offers = struct {
    session: ?Approval = null,
    project: ?Approval = null,
};

/// Only what would let the whole call run by itself.
pub fn offers(arena: std.mem.Allocator, p: decide_mod.Policy, targets: []const Target, v: decide_mod.Verdict) std.mem.Allocator.Error!Offers {
    if (v.decision != .ask or v.why == .danger or v.why == .unverified) return .{};
    const a = candidate(p, targets[v.target]) orelse return .{};
    var with = p;
    with.session_approvals = try std.mem.concat(arena, Approval, &.{ p.session_approvals, &.{a} });
    if (decide_mod.decide(with, targets).decision != .allow) return .{};
    return .{ .session = a, .project = if (a == .edits) null else a };
}

fn candidate(p: decide_mod.Policy, t: Target) ?Approval {
    switch (t.subject) {
        .other => return null,
        .web => |s| return if (s.len > 0) .{ .site = s } else null,
        .command => |c| {
            const words = c.plain orelse return null;
            const f = patterns.form(words);
            return .{ .command = .{ .words = words[0..f.words], .start = f.start } };
        },
        .read, .edit => |x| {
            const edit = t.subject == .edit;
            if (x.inside) return if (edit) .edits else null;
            const folder = if (x.folder) x.real else std.fs.path.dirnamePosix(x.real) orelse return null;
            if (std.mem.eql(u8, folder, "/")) return null;
            // Not the home folder or one above it.
            for ([_]?[]const u8{ p.places.home, p.places.real_home }) |home| if (home) |h| if (patterns.below(h, folder) != null) return null;
            return .{ .folder = .{ .path = folder, .edit = edit } };
        },
    }
}

/// What will be allowed, in one line. Words are quoted so that the line can be read in one way only.
pub fn text(arena: std.mem.Allocator, a: Approval) std.mem.Allocator.Error![]const u8 {
    switch (a) {
        .edits => return "all edits in this project",
        .site => |s| return std.fmt.allocPrint(arena, "web pages of {s}", .{s}),
        .folder => |f| return std.fmt.allocPrint(arena, "{s} everything in {s}", .{ if (f.edit) "edit" else "read", f.path }),
        .command => |c| {
            var out: std.ArrayList(u8) = .empty;
            for (c.words, 0..) |w, i| {
                if (i > 0) try out.append(arena, ' ');
                try out.appendSlice(arena, try lex.quoteWord(arena, w));
            }
            if (c.start) try out.appendSlice(arena, " …");
            return out.items;
        },
    }
}
```

Create `src/permissions/types.zig`:

```zig
//! What the parts of `permissions` share.
const std = @import("std");
const command = @import("command.zig");

pub const Effect = enum { read, write, exec, net, meta };
pub const Decision = enum { allow, ask, deny };

pub const Mode = enum {
    ask,
    accept_edits,
    auto,
    full_access,

    pub const names = [_][]const u8{ "ask", "accept-edits", "auto", "full-access" };

    pub fn name(m: Mode) []const u8 {
        return names[@backingInt(m)];
    }
    pub fn parse(text: []const u8) ?Mode {
        for (names, 0..) |n, i| if (std.mem.eql(u8, n, text)) return @fromBackingInt(@intCast(i));
        return null;
    }
    /// The mode after this one for Shift-Tab, which never leads to `full_access`.
    pub fn next(m: Mode) Mode {
        return switch (m) {
            .ask => .accept_edits,
            .accept_edits => .auto,
            .auto, .full_access => .ask,
        };
    }
};

pub const Tool = enum { read, edit, shell, web, any };

pub const max_rules = 500;
pub const max_pattern_bytes = 1024;

pub const Rule = struct {
    tool: Tool,
    /// Null: everything.
    pattern: ?[]const u8 = null,
    action: Decision,
    /// cx does not understand it, so it may match anything of its tool. Only a project has these.
    unclear: bool = false,
    /// The config file, for messages.
    source: []const u8 = "",
};

pub const Approval = union(enum) {
    /// Every edit in the project. Only for a session.
    edits,
    /// A folder outside the project with all that is in it, symlinks resolved.
    folder: struct { path: []const u8, edit: bool },
    command: Command,
    /// As `patterns.site` gives it.
    site: []const u8,

    pub const Command = struct {
        words: []const []const u8,
        /// More words may follow.
        start: bool,
    };

    pub fn eql(a: Approval, b: Approval) bool {
        if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
        return switch (a) {
            .edits => true,
            .folder => |x| x.edit == b.folder.edit and std.mem.eql(u8, x.path, b.folder.path),
            .site => |x| std.mem.eql(u8, x, b.site),
            .command => |x| same: {
                if (x.start != b.command.start or x.words.len != b.command.words.len) break :same false;
                for (x.words, b.command.words) |v, w| if (!std.mem.eql(u8, v, w)) break :same false;
                break :same true;
            },
        };
    }

    pub fn dupe(a: Approval, gpa: std.mem.Allocator) std.mem.Allocator.Error!Approval {
        return switch (a) {
            .edits => .edits,
            .folder => |x| .{ .folder = .{ .path = try gpa.dupe(u8, x.path), .edit = x.edit } },
            .site => |x| .{ .site = try gpa.dupe(u8, x) },
            .command => |x| copy: {
                const words = try gpa.alloc([]const u8, x.words.len);
                for (words, x.words) |*to, w| to.* = try gpa.dupe(u8, w);
                break :copy .{ .command = .{ .words = words, .start = x.start } };
            },
        };
    }
};

/// One thing that a call touches, with all that was found out about it.
pub const Target = struct {
    subject: Subject,
    /// For messages and prompts.
    text: []const u8,
    /// Why it is dangerous; null when it is not.
    danger: ?[]const u8 = null,

    pub const Subject = union(enum) {
        read: Path,
        edit: Path,
        command: Command,
        /// As `patterns.site` gives it.
        web: []const u8,
        /// Of a tool that cx knows nothing more about.
        other,
    };
    pub const Path = struct {
        /// Both absolute; `real` has symlinks resolved.
        given: []const u8,
        real: []const u8,
        /// In the project, judged by `real`.
        inside: bool,
        /// cx's or git's own settings: see `patterns.guarded`.
        guarded: bool = false,
        folder: bool = false,
    };
    pub const Command = struct {
        /// Every simple command, as `command.Line.every` has them.
        all: []const command.Simple,
        parsed: bool,
        /// The line is this one command, and cx understands it completely.
        plain: ?[]const []const u8 = null,
        /// Every operand of `plain` is a path in the project.
        operands_inside: bool = false,
        read_only: bool = false,
    };
};
```

- [ ] **Step 4: Run the tests.**

Run: `task test`
Expected: exit 0, with the tests named `R2, R16: edits`, `R6: rules, approvals and the mode, in this order`, `R15: what is remembered`, `R17, R21: sites`, `R1: every cell of the table`, `R6, R7: what holds for every combination`, `R16, R21: a path that leads somewhere else`, `R21: paths` and `R21: commands`.

- [ ] **Step 5: Search for inputs that break the parsers.**

Run: `for t in permission_command permission_patterns git_config git_index; do zig build fuzz -Dfuzz-target=$t --fuzz=100000 || echo "FAILED $t"; done`
Expected: no `FAILED`. Fix what it finds in the code, not in the fuzz test.

- [ ] **Step 6: Check everything and commit.**

Run: `task ci`
Expected: exit 0.

```bash
git add -A && git status --short
git commit -m "feat(permissions): rules, approvals and the decision"
```

### Task 4: Remembered approvals

**Implements:** R18, R20 (removing), R5 (the mode is shared with a running turn)

**Files:**
- Create: `src/permissions/state.zig`, `src/permissions/store.zig`, `tests/fuzz/corpus/permission_store/seed-1.bin`
- Modify: `src/fuzz_targets.zig`, `src/permissions/permissions.zig`, `tests/fuzz/targets.json`
- Test: `src/permissions/store.zig`, `src/permissions/state.zig`

**Interfaces:**
- Consumes: `permissions.Approval`, `Policy` and `Places` from Task 3; `shared` for opening only regular files, locking and replacing a file (as `src/auth` does for `auth.json`)
- Produces:
  - `src/permissions/store.zig`: `pub const Store = struct`; `pub const Change = union(enum) { add: Approval, remove: Approval };`; `pub const file_name = "permissions.json";`; `pub const max_file_bytes = 1 << 20;`; `pub const max_per_project = 1000;`
  - `src/permissions/state.zig`: `pub const State = struct`; `pub const Options = struct`; `pub fn init(gpa: std.mem.Allocator, io: std.Io, o: Options) State`; `pub fn load(s: *State) !void`; `pub fn getMode(s: *State) types.Mode`; `pub fn setMode(s: *State, mode: types.Mode) void`; `pub fn policy(s: *State, arena: std.mem.Allocator) std.mem.Allocator.Error!decide_mod.Policy`; `pub fn remember(s: *State, scope: Scope, a: Approval) !void`; `pub fn forget(s: *State, scope: Scope, a: Approval) !void`; `pub fn endSession(s: *State) void`; `pub const Scope = enum { session, project };`; `pub const max_session = 1000;`

**Know this first:**
- `Store.change` reads the file again under the lock before it writes, so that two cx processes keep each other's entries.
- `Store.change` copies the approval it gets. The caller's memory belongs to one tool call and is freed after it; without the copy the next decision reads freed memory. The test `R18: a remembered approval does not depend on the memory of the call` is there for that.
- A broken file is never overwritten: `change` fails with `error.Corrupt`, and the call still runs (Task 9).

- [ ] **Step 1: Write the failing tests.**

Run:

```bash
mkdir -p tests/fuzz/corpus/permission_store && echo JgAAAHsicHJvamVjdHMiOnsiL3IiOlt7InNpdGUiOiJhLmNvbSJ9XX19 | base64 -d > tests/fuzz/corpus/permission_store/seed-1.bin
```

Patch `src/fuzz_targets.zig`:

```diff
--- a/src/fuzz_targets.zig
+++ b/src/fuzz_targets.zig
@@ -9,6 +9,7 @@ test {
     _ = @import("auth/github_device.zig");
     _ = @import("config/jsonc.zig");
     _ = @import("permissions/permissions_fuzz.zig");
+    _ = @import("permissions/store.zig");
     _ = @import("gateway/sse.zig");
     _ = @import("gateway/recovery.zig");
     _ = @import("gateway/fake.zig");
```

Patch `src/permissions/permissions.zig`:

```diff
--- a/src/permissions/permissions.zig
+++ b/src/permissions/permissions.zig
@@ -8,6 +8,8 @@ pub const git_repo = @import("git_repo.zig");
 pub const patterns = @import("patterns.zig");
 pub const read_only = @import("read_only.zig");
 pub const suggest = @import("suggest.zig");
+pub const State = @import("state.zig").State;
+pub const Scope = @import("state.zig").Scope;
 pub const Effect = types.Effect;
 pub const Decision = types.Decision;
 pub const Mode = types.Mode;
@@ -29,6 +31,7 @@ pub fn m1Default(effect: Effect) Decision {
 test {
     std.testing.refAllDecls(@This());
     _ = @import("command_lex.zig");
+    _ = @import("store.zig");
     _ = @import("logic_test.zig");
     _ = @import("permissions_fuzz.zig");
 }
```

Create `src/permissions/state.zig` with its tests:

```zig
test "R18, R24: the state of a session" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(home);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const o: State.Options = .{ .home = home, .places = .{ .root = "/p", .real_root = "/p", .home = null } };
    const site: Approval = .{ .site = "a.com" };
    {
        var s: State = .init(gpa, io, o);
        defer s.deinit();
        try s.load();
        try s.remember(.session, site);
        try s.remember(.session, site);
        try s.remember(.session, .edits);
        try s.remember(.project, site);
        try s.remember(.project, .{ .command = .{ .words = &.{ "zig", "build" }, .start = true } });
        try std.testing.expectError(error.OnlyForSession, s.remember(.project, .edits));
        const before = try s.policy(a);
        try std.testing.expectEqual(@as(usize, 2), before.session_approvals.len);
        try std.testing.expectEqual(@as(usize, 2), before.project_approvals.len);
        s.setMode(.auto);
        try s.forget(.session, site);
        s.endSession();
        const after = try s.policy(a);
        try std.testing.expectEqual(@as(usize, 0), after.session_approvals.len);
        try std.testing.expectEqual(@as(usize, 2), after.project_approvals.len);
        try std.testing.expect(after.mode == .auto and before.mode == .ask);
        try std.testing.expectEqualStrings("a.com", before.session_approvals[0].site); // a copy
    }
    var s: State = .init(gpa, io, o);
    defer s.deinit();
    try s.load();
    try s.forget(.project, site);
    const p = try s.policy(a);
    try std.testing.expectEqual(@as(usize, 1), p.project_approvals.len);
    try std.testing.expect(p.project_approvals[0].command.start);
    for (0..max_session) |i| try s.remember(.session, .{ .site = try std.fmt.allocPrint(a, "{d}", .{i}) });
    try std.testing.expectError(error.TooManyApprovals, s.remember(.session, site));
}

test "R18: a remembered approval does not depend on the memory of the call" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(home);
    var s: State = .init(gpa, io, .{ .home = home, .places = .{ .root = "/p", .real_root = "/p", .home = null, .real_home = null } });
    defer s.deinit();
    for ([_]Scope{ .session, .project }) |scope| {
        var site = "a.com".*;
        try s.remember(scope, .{ .site = &site });
        @memset(&site, 'x');
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const p = try s.policy(arena.allocator());
        const list = if (scope == .session) p.session_approvals else p.project_approvals;
        try std.testing.expectEqualStrings("a.com", list[0].site);
    }
}
```

Create `src/permissions/store.zig` with its tests:

```zig
test "R18: approvals are kept for each project, and removed" {
    var t = try TestHome.init();
    defer t.deinit();
    const a = t.arena.allocator();
    const one = t.store("/one");
    try std.testing.expectEqual(@as(usize, 0), (try one.load(a)).len);
    const all = [_]Approval{ .{ .command = .{ .words = &.{ "zig", "build" }, .start = true } }, .{ .command = .{ .words = &.{ "x", "a b" }, .start = false } }, .{ .folder = .{ .path = "/data", .edit = false } }, .{ .folder = .{ .path = "/data", .edit = true } }, .{ .site = "a.com" } };
    for (all) |x| _ = try one.change(a, .{ .add = x });
    _ = try one.change(a, .{ .add = all[0] }); // not twice
    const got = try one.load(a);
    try std.testing.expectEqual(all.len, got.len);
    for (all) |x| {
        for (got) |g| {
            if (g.eql(x)) break;
        } else return error.Missing;
    }
    try std.testing.expectEqual(@as(usize, 0), (try t.store("/two").load(a)).len);
    _ = try t.store("/two").change(a, .{ .add = all[4] });
    for (all) |x| _ = try one.change(a, .{ .remove = x });
    try std.testing.expectEqual(@as(usize, 0), (try one.load(a)).len);
    try std.testing.expectEqual(@as(usize, 1), (try t.store("/two").load(a)).len);
    const st = try t.tmp.dir.statFile(std.testing.io, file_name, .{});
    try std.testing.expectEqual(@as(u32, 0o600), @as(u32, @intCast(st.permissions.toMode() & 0o777)));
    try std.testing.expectError(error.OnlyForSession, one.change(a, .{ .add = .edits }));
}

test "R18: a broken file stays as it is, and a pipe holds up nothing" {
    const io = std.testing.io;
    for ([_][]const u8{ "", "{", "[]", "{\"projects\":{\"/one\":[{}]}}", "{\"projects\":{\"/one\":[{\"site\":\"a\",\"read\":\"/x\"}]}}", "{\"projects\":{\"/one\":[{\"read\":\"x\"}]}}", "{\"projects\":{\"/one\":[{\"command\":[]}]}}", "{\"other\":1}" }) |text| {
        var t = try TestHome.init();
        defer t.deinit();
        const a = t.arena.allocator();
        try t.tmp.dir.writeFile(io, .{ .sub_path = file_name, .data = text });
        try std.testing.expectError(error.Corrupt, t.store("/one").load(a));
        try std.testing.expectError(error.Corrupt, t.store("/one").change(a, .{ .add = .{ .site = "b" } }));
        try std.testing.expectEqualStrings(text, try t.tmp.dir.readFileAlloc(io, file_name, a, .limited(1000)));
    }
    var t = try TestHome.init();
    defer t.deinit();
    const a = t.arena.allocator();
    try shared.regular_file.makePipe(try std.fs.path.join(a, &.{ t.home, file_name }));
    try std.testing.expectError(error.NotRegularFile, t.store("/one").load(a));
    try std.testing.expectError(error.NotRegularFile, t.store("/one").change(a, .{ .add = .{ .site = "b" } }));
}

test "R18: the number of approvals and the size of the file are limited" {
    var t = try TestHome.init();
    defer t.deinit();
    const a = t.arena.allocator();
    var text: std.ArrayList(u8) = .empty;
    try text.appendSlice(a, "{\"projects\":{\"/one\":[");
    for (0..max_per_project) |i| try text.print(a, "{s}{{\"site\":\"{d}\"}}", .{ if (i > 0) "," else "", i });
    try text.appendSlice(a, "]}}");
    try t.tmp.dir.writeFile(std.testing.io, .{ .sub_path = file_name, .data = text.items });
    try std.testing.expectEqual(@as(usize, max_per_project), (try t.store("/one").load(a)).len);
    try std.testing.expectError(error.TooManyApprovals, t.store("/one").change(a, .{ .add = .{ .site = "x" } }));
    const long = try a.alloc(u8, max_file_bytes);
    @memset(long, 'a');
    try std.testing.expectError(error.TooManyApprovals, t.store("/two").change(a, .{ .add = .{ .site = long } }));
}

test "R18: processes that store at once keep each other's approvals" {
    var t = try TestHome.init();
    defer t.deinit();
    const io = std.testing.io;
    const S = struct {
        fn go(s: Store, n: usize) anyerror!void {
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            for (0..10) |i| _ = try s.change(arena.allocator(), .{ .add = .{ .site = try std.fmt.allocPrint(arena.allocator(), "{d}-{d}", .{ n, i }) } });
        }
    };
    var tasks: [4]std.Io.Future(anyerror!void) = undefined;
    for (&tasks, 0..) |*x, n| x.* = try io.concurrent(S.go, .{ t.store("/one"), n });
    for (&tasks) |*x| try x.await(io);
    try std.testing.expectEqual(@as(usize, 40), (try t.store("/one").load(t.arena.allocator())).len);
}

test "fuzz: permission_store" {
    try std.testing.fuzz({}, struct {
        fn one(_: void, smith: *std.testing.Smith) !void {
            var buf: [2048]u8 = undefined;
            const bytes = buf[0..smith.slice(&buf)];
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            const got = parse(arena.allocator(), bytes, "/r") catch return;
            for (got) |x| try std.testing.expect(x != .edits and fromEntry(toEntry(x).?) != null);
        }
    }.one, .{ .corpus = &.{@import("fuzz_seed").slice("{\"projects\":{\"/r\":[{\"command\":[\"zig\",\"build\"],\"start\":true},{\"read\":\"/data\"},{\"edit\":\"/d\"},{\"site\":\"a.com\"}]}}")} });
}
```

Patch `tests/fuzz/targets.json`:

```diff
--- a/tests/fuzz/targets.json
+++ b/tests/fuzz/targets.json
@@ -26,5 +26,6 @@
   {"name": "permission_command", "module": "cx", "test": "fuzz: permission_command", "iterations": 200000},
   {"name": "permission_patterns", "module": "cx", "test": "fuzz: permission_patterns", "iterations": 200000},
   {"name": "git_config", "module": "cx", "test": "fuzz: git_config", "iterations": 200000},
-  {"name": "git_index", "module": "cx", "test": "fuzz: git_index", "iterations": 200000}
+  {"name": "git_index", "module": "cx", "test": "fuzz: git_index", "iterations": 200000},
+  {"name": "permission_store", "module": "cx", "test": "fuzz: permission_store", "iterations": 100000}
 ] }
```

- [ ] **Step 2: Run them to see them fail.**

Run: `task test`
Expected: FAIL to compile, among others with `src/permissions/store.zig: error: use of undeclared identifier 'TestHome'`.

- [ ] **Step 3: Write the code.**

Put this at the top of `src/permissions/state.zig`, above the tests:

```zig
//! What lives longer than a call: the mode, the rules and the approvals. The UI changes it
//! while a turn reads it, so every access takes the mutex, and a decision gets a copy.
const std = @import("std");
const decide_mod = @import("decide.zig");
const patterns = @import("patterns.zig");
const store_mod = @import("store.zig");
const types = @import("types.zig");
const Approval = types.Approval;

/// Most approvals of a session.
pub const max_session = 1000;

pub const Scope = enum { session, project };

pub const State = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    /// Borrowed, like the places. They do not change.
    user_rules: []const types.Rule,
    project_rules: []const types.Rule,
    places: patterns.Places,
    store: store_mod.Store,
    mutex: std.Io.Mutex = .init,
    // Under `mutex`:
    mode: types.Mode,
    session: std.ArrayList(Approval) = .empty,
    session_arena: std.heap.ArenaAllocator,
    project: []const Approval = &.{},
    project_arena: std.heap.ArenaAllocator,

    pub const Options = struct {
        mode: types.Mode = .ask,
        user_rules: []const types.Rule = &.{},
        project_rules: []const types.Rule = &.{},
        places: patterns.Places,
        /// CX_HOME.
        home: []const u8,
    };

    pub fn init(gpa: std.mem.Allocator, io: std.Io, o: Options) State {
        return .{
            .gpa = gpa,
            .io = io,
            .user_rules = o.user_rules,
            .project_rules = o.project_rules,
            .places = o.places,
            .store = .{ .io = io, .home = o.home, .root = o.places.real_root },
            .mode = o.mode,
            .session_arena = .init(gpa),
            .project_arena = .init(gpa),
        };
    }

    pub fn deinit(s: *State) void {
        s.session_arena.deinit();
        s.project_arena.deinit();
        s.* = undefined;
    }

    /// Reads the project's approvals. On an error there are none.
    pub fn load(s: *State) !void {
        var arena = std.heap.ArenaAllocator.init(s.gpa);
        errdefer arena.deinit();
        const list = try s.store.load(arena.allocator());
        s.setProject(arena, list);
    }

    /// `arena` as it is after `list` was made in it.
    fn setProject(s: *State, arena: std.heap.ArenaAllocator, list: []const Approval) void {
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        s.project_arena.deinit();
        s.project_arena = arena;
        s.project = list;
    }

    pub fn getMode(s: *State) types.Mode {
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        return s.mode;
    }

    pub fn setMode(s: *State, mode: types.Mode) void {
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        s.mode = mode;
    }

    /// For one decision. The lists are copied to `arena`; rules are borrowed.
    pub fn policy(s: *State, arena: std.mem.Allocator) std.mem.Allocator.Error!decide_mod.Policy {
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        return .{
            .mode = s.mode,
            .user_rules = s.user_rules,
            .project_rules = s.project_rules,
            .places = s.places,
            .session_approvals = try copy(arena, s.session.items),
            .project_approvals = try copy(arena, s.project),
        };
    }

    fn copy(arena: std.mem.Allocator, list: []const Approval) std.mem.Allocator.Error![]const Approval {
        const out = try arena.alloc(Approval, list.len);
        for (list, out) |x, *to| to.* = try x.dupe(arena);
        return out;
    }

    pub fn remember(s: *State, scope: Scope, a: Approval) !void {
        if (scope == .project) return s.change(.{ .add = a });
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        for (s.session.items) |x| if (x.eql(a)) return;
        if (s.session.items.len >= max_session) return error.TooManyApprovals;
        const own = s.session_arena.allocator();
        try s.session.append(own, try a.dupe(own));
    }

    pub fn forget(s: *State, scope: Scope, a: Approval) !void {
        if (scope == .project) return s.change(.{ .remove = a });
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        for (s.session.items, 0..) |x, i| if (x.eql(a)) {
            _ = s.session.orderedRemove(i);
            return;
        };
    }

    fn change(s: *State, c: store_mod.Change) !void {
        var arena = std.heap.ArenaAllocator.init(s.gpa);
        errdefer arena.deinit();
        const list = try s.store.change(arena.allocator(), c);
        s.setProject(arena, list);
    }

    /// `/clear` and `/resume`.
    pub fn endSession(s: *State) void {
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        s.session = .empty;
        _ = s.session_arena.reset(.free_all);
    }
};
```

Put this at the top of `src/permissions/store.zig`, above the tests:

```zig
//! `<home>/permissions.json`: the approvals of each project. Every change is made under
//! `permissions.lock` to what the file has then, and replaces the file, so that two cx
//! processes keep each other's entries. A file that cannot be read is never overwritten.
const std = @import("std");
const shared = @import("../shared/shared.zig");
const types = @import("types.zig");
const Approval = types.Approval;

pub const max_file_bytes = 1 << 20;
pub const max_per_project = 1000;
pub const file_name = "permissions.json";
const lock_name = "permissions.lock";

const Permissions = std.Io.File.Permissions;
const file_perm: Permissions = .fromMode(0o600);
const dir_perm: Permissions = .fromMode(0o700);

/// As in the file. One of the last four is set.
const Entry = struct {
    command: ?[]const []const u8 = null,
    /// Of `command`: more words may follow.
    start: bool = false,
    read: ?[]const u8 = null,
    edit: ?[]const u8 = null,
    site: ?[]const u8 = null,
};
const File = struct { projects: std.json.ArrayHashMap([]const Entry) = .{} };

/// The approvals in the bytes of the file for the project `root`. All of it in `arena`.
pub fn parse(arena: std.mem.Allocator, bytes: []const u8, root: []const u8) error{ OutOfMemory, Corrupt }![]const Approval {
    const f = try decode(arena, bytes);
    return approvals(arena, f.projects.map.get(root) orelse return &.{});
}

fn decode(arena: std.mem.Allocator, bytes: []const u8) error{ OutOfMemory, Corrupt }!File {
    // Another field may be one that a later cx needs: it must not get lost.
    return std.json.parseFromSliceLeaky(File, arena, bytes, .{ .allocate = .alloc_always }) catch |e| if (e == error.OutOfMemory) error.OutOfMemory else error.Corrupt;
}

fn approvals(arena: std.mem.Allocator, list: []const Entry) error{ OutOfMemory, Corrupt }![]const Approval {
    if (list.len > max_per_project) return error.Corrupt;
    const out = try arena.alloc(Approval, list.len);
    for (list, out) |e, *a| a.* = fromEntry(e) orelse return error.Corrupt;
    return out;
}

fn fromEntry(e: Entry) ?Approval {
    const set = @as(u8, @intFromBool(e.command != null)) + @intFromBool(e.read != null) + @intFromBool(e.edit != null) + @intFromBool(e.site != null);
    if (set != 1 or (e.start and e.command == null)) return null;
    if (e.command) |w| return if (w.len > 0) .{ .command = .{ .words = w, .start = e.start } } else null;
    if (e.site) |s| return if (s.len > 0) .{ .site = s } else null;
    const path = e.read orelse e.edit.?;
    if (path.len < 2 or path[0] != '/') return null;
    return .{ .folder = .{ .path = path, .edit = e.edit != null } };
}

fn toEntry(a: Approval) ?Entry {
    return switch (a) {
        .edits => null, // only for a session
        .command => |c| .{ .command = c.words, .start = c.start },
        .site => |s| .{ .site = s },
        .folder => |f| if (f.edit) .{ .edit = f.path } else .{ .read = f.path },
    };
}

pub const Change = union(enum) { add: Approval, remove: Approval };

pub const Store = struct {
    io: std.Io,
    /// CX_HOME.
    home: []const u8,
    /// The project's root with symlinks resolved.
    root: []const u8,

    pub fn load(s: Store, arena: std.mem.Allocator) ![]const Approval {
        return approvals(arena, (try s.read(arena)).projects.map.get(s.root) orelse return &.{});
    }

    fn read(s: Store, arena: std.mem.Allocator) !File {
        const path = try std.fs.path.join(arena, &.{ s.home, file_name });
        const bytes = shared.regular_file.readAlloc(s.io, path, arena, max_file_bytes) catch |e| switch (e) {
            error.FileNotFound => return .{},
            else => return e,
        };
        return decode(arena, bytes);
    }

    /// Returns the approvals of the project after the change.
    /// Nothing of the result points into `c`, whose memory may end with the call it is about.
    pub fn change(s: Store, arena: std.mem.Allocator, c: Change) ![]const Approval {
        const cwd = std.Io.Dir.cwd();
        _ = try cwd.createDirPathStatus(s.io, s.home, dir_perm);
        const lock = try cwd.createFile(s.io, try std.fs.path.join(arena, &.{ s.home, lock_name }), .{ .truncate = false, .lock = .exclusive, .permissions = file_perm });
        defer lock.close(s.io);
        var f = try s.read(arena);
        const old = f.projects.map.get(s.root) orelse &.{};
        var list: std.ArrayList(Entry) = .empty;
        const it = switch (c) {
            .add, .remove => |a| a,
        };
        for (old) |e| {
            const a = fromEntry(e) orelse return error.Corrupt;
            if (!a.eql(it)) try list.append(arena, e);
        }
        if (c == .add) {
            if (list.items.len >= max_per_project) return error.TooManyApprovals;
            try list.append(arena, toEntry(try it.dupe(arena)) orelse return error.OnlyForSession);
        }
        if (list.items.len > 0) try f.projects.map.put(arena, s.root, list.items) else _ = f.projects.map.orderedRemove(s.root);
        try s.write(arena, f);
        return approvals(arena, list.items);
    }

    fn write(s: Store, arena: std.mem.Allocator, f: File) !void {
        const data = try std.json.Stringify.valueAlloc(arena, f, .{ .emit_null_optional_fields = false, .whitespace = .indent_1 });
        // `readAlloc` refuses a file of just this size.
        if (data.len >= max_file_bytes) return error.TooManyApprovals;
        const cwd = std.Io.Dir.cwd();
        var rnd: [8]u8 = undefined;
        s.io.random(&rnd);
        const tmp = try std.fmt.allocPrint(arena, "{s}/" ++ file_name ++ ".{s}.tmp", .{ s.home, &std.fmt.bytesToHex(rnd, .lower) });
        {
            var file = try cwd.createFile(s.io, tmp, .{ .exclusive = true, .permissions = file_perm });
            defer file.close(s.io);
            errdefer s.discard(tmp);
            try file.writeStreamingAll(s.io, data);
            try file.sync(s.io);
        }
        errdefer s.discard(tmp);
        try cwd.rename(tmp, cwd, try std.fs.path.join(arena, &.{ s.home, file_name }), s.io);
    }

    /// Does not take up a cancel that comes in meanwhile.
    fn discard(s: Store, tmp: []const u8) void {
        const was = s.io.swapCancelProtection(.blocked);
        defer _ = s.io.swapCancelProtection(was);
        std.Io.Dir.cwd().deleteFile(s.io, tmp) catch {};
    }
};

const TestHome = struct {
    tmp: std.testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    home: []const u8,

    fn init() !TestHome {
        var t: TestHome = .{ .tmp = std.testing.tmpDir(.{}), .arena = .init(std.testing.allocator), .home = undefined };
        t.home = try t.tmp.dir.realPathFileAlloc(std.testing.io, ".", t.arena.allocator());
        return t;
    }
    fn deinit(t: *TestHome) void {
        t.arena.deinit();
        t.tmp.cleanup();
    }
    fn store(t: *TestHome, root: []const u8) Store {
        return .{ .io = std.testing.io, .home = t.home, .root = root };
    }
};
```

- [ ] **Step 4: Run the tests.**

Run: `task test`
Expected: exit 0, with the tests that start with `R18`.

- [ ] **Step 5: Search for inputs that break the parser.**

Run: `zig build fuzz -Dfuzz-target=permission_store --fuzz=100000`
Expected: exit 0.

- [ ] **Step 6: Check everything and commit.**

Run: `task ci`
Expected: exit 0.

```bash
git add -A && git status --short
git commit -m "feat(permissions): approvals kept for a session or a project"
```

### Task 5: Rules and the mode in config files

**Implements:** R3 (config), R21 (limits), R22, R29 (`schema/config.json`)

**Files:**
- Create: `src/config/permission_rules.zig`, `tests/fuzz/corpus/permission_rules/seed-1.bin`
- Modify: `schema/config.json`, `src/config/config.zig`, `src/config/load.zig` (`load`, `mergeText`, `sanitizeProject`), `src/config/schema.zig`, `src/config/types.zig`, `src/fuzz_targets.zig`, `tests/fuzz/targets.json`
- Test: `src/config/load.zig`, `src/config/permission_rules.zig`

**Interfaces:**
- Consumes: `permissions.Rule`, `Mode.parse`, `patterns.valid`, `max_rules`, `max_pattern_bytes` from Task 3; `load`, `sanitizeProject` and `mergeText` in `src/config/load.zig`
- Produces:
  - `src/config/permission_rules.zig`: `pub fn takeUser(a: std.mem.Allocator, layer: *std.json.Value, source: []const u8, rules: *std.ArrayList(Rule), problem: *Problem) error{ OutOfMemory, Invalid }!void`; `pub fn takeProject(a: std.mem.Allocator, layer: *std.json.Value, source: []const u8, rules: *std.ArrayList(Rule), warnings: *std.ArrayList([]const u8)) error{OutOfMemory}!void`; `pub const Problem = struct { key: []const u8 = "permissions", text: []const u8 = "" };`
  - `config.Loaded` gets `user_rules: []const permissions.Rule` and `project_rules: []const permissions.Rule`
  - `Config.permission_mode` is one of `permissions.Mode.names` or null after loading, and never comes from a project

**Know this first:**
- For a project's file the two keys are taken out before its types are checked. So `"permissions": 1` in a project gives a warning and one rule that may deny anything, not an error at the start. A key that is there twice cannot be told apart from a lost "deny", so it gives a rule that may deny anything.
- Warnings show text of a repository: they go through the same sanitizing as the existing ones.

- [ ] **Step 1: Write the failing tests.**

Run:

```bash
mkdir -p tests/fuzz/corpus/permission_rules && echo MwAAAFt7InRvb2wiOiJyZWFkIiwicGF0dGVybiI6IioucGVtIiwiYWN0aW9uIjoiZGVueSJ9XQ== | base64 -d > tests/fuzz/corpus/permission_rules/seed-1.bin
```

Patch `src/config/config.zig`:

```diff
--- a/src/config/config.zig
+++ b/src/config/config.zig
@@ -18,5 +18,6 @@ test {
     _ = @import("jsonc.zig");
     _ = @import("types.zig");
     _ = @import("load.zig");
+    _ = @import("permission_rules.zig");
     _ = @import("schema.zig");
 }
```

Patch `src/config/load.zig`:

```diff
--- a/src/config/load.zig
+++ b/src/config/load.zig
@@ -579,3 +605,103 @@ test "unreadable config path is ConfigInvalid with the path in lastError" {
     try std.testing.expectError(error.ConfigInvalid, f.load_());
     try std.testing.expect(std.mem.indexOf(u8, lastError(), "repo/cx.jsonc:1:1: ") != null);
 }
+
+const TestLayers = struct {
+    tmp: std.testing.TmpDir,
+    arena: std.heap.ArenaAllocator,
+    env: std.process.Environ.Map,
+    repo: []const u8,
+
+    /// Either may be empty: no such file.
+    fn init(user: []const u8, project: []const u8) !TestLayers {
+        const io = std.testing.io;
+        var t: TestLayers = .{ .tmp = std.testing.tmpDir(.{}), .arena = .init(std.testing.allocator), .env = .init(std.testing.allocator), .repo = undefined };
+        try t.tmp.dir.createDirPath(io, "home");
+        try t.tmp.dir.createDirPath(io, "repo/.git");
+        if (user.len > 0) try t.tmp.dir.writeFile(io, .{ .sub_path = "home/config.jsonc", .data = user });
+        if (project.len > 0) try t.tmp.dir.writeFile(io, .{ .sub_path = "repo/cx.jsonc", .data = project });
+        const a = t.arena.allocator();
+        const base = try t.tmp.dir.realPathFileAlloc(io, ".", a);
+        try t.env.put("CX_HOME", try std.fs.path.join(a, &.{ base, "home" }));
+        t.repo = try std.fs.path.join(a, &.{ base, "repo" });
+        return t;
+    }
+    fn deinit(t: *TestLayers) void {
+        t.env.deinit();
+        t.arena.deinit();
+        t.tmp.cleanup();
+    }
+    fn load(t: *TestLayers) !Loaded {
+        return @import("load.zig").load(std.testing.allocator, std.testing.io, &t.env, t.repo);
+    }
+};
+
+test "R22: the rules of the user and of the project stay apart, in the order of the layers" {
+    var t = try TestLayers.init(
+        \\{"permissions":[{"tool":"shell","pattern":"python *","action":"allow"}],"permission_mode":"auto"}
+    ,
+        \\{"permissions":[{"tool":"edit","pattern":"gen/","action":"deny"},{"tool":"*","action":"allow"},{"tool":"web","action":"ask"}],"permission_mode":"auto"}
+    );
+    defer t.deinit();
+    try t.env.put("CX_CONFIG_CONTENT", "{\"permissions\":[{\"tool\":\"read\",\"action\":\"ask\"}]}");
+    var l = try t.load();
+    defer l.deinit();
+    try std.testing.expectEqual(@as(usize, 2), l.user_rules.len);
+    try std.testing.expectEqualStrings("python *", l.user_rules[0].pattern.?);
+    try std.testing.expectEqualStrings("CX_CONFIG_CONTENT", l.user_rules[1].source);
+    try std.testing.expectEqual(@as(usize, 2), l.project_rules.len);
+    try std.testing.expect(l.project_rules[0].action == .deny and l.project_rules[1].tool == .web);
+    try std.testing.expectEqualStrings("auto", l.value.permission_mode.?); // the user's
+    try std.testing.expectEqual(@as(usize, 2), l.warnings.len);
+    for (l.warnings) |w| try std.testing.expect(std.mem.indexOf(u8, w, "repo/cx.jsonc: ignored") != null);
+}
+
+test "R22: nothing in a project's permissions keeps cx from starting" {
+    const C = struct { []const u8, ?permissions.RuleTool };
+    var many: std.ArrayList(u8) = .empty;
+    defer many.deinit(std.testing.allocator);
+    try many.appendSlice(std.testing.allocator, "{\"permissions\":[");
+    for (0..permissions.max_rules) |_| try many.appendSlice(std.testing.allocator, "{\"tool\":\"read\",\"pattern\":\"x\",\"action\":\"ask\"},");
+    try many.appendSlice(std.testing.allocator, "{\"tool\":\"web\",\"action\":\"deny\"},{\"tool\":\"web\",\"action\":\"deny\"}]}");
+    for ([_]C{
+        .{ "{\"permissions\":1}", .any },
+        .{ "{\"permissions\":[1]}", .any },
+        .{ "{\"permissions\":[{\"tool\":\"shell\",\"action\":\"denny\"}]}", .shell },
+        .{ "{\"permissions\":[{\"tool\":\"shel\",\"action\":\"deny\"}]}", .any },
+        .{ "{\"permissions\":[{\"tool\":\"edit\",\"patern\":\"x\",\"action\":\"deny\"}]}", .edit },
+        .{ "{\"permissions\":[{\"tool\":\"edit\",\"pattern\":\"" ++ @as([1025]u8, @splat('a')) ++ "\",\"action\":\"deny\"}]}", .edit },
+        .{ "{\"permissions\":[{\"tool\":\"read\",\"pattern\":\"!x\",\"action\":\"ask\"}]}", .read },
+        .{ many.items, .web },
+        .{ "{\"permissions\":[{\"tool\":\"shel\",\"action\":\"allow\"}]}", null },
+        .{ "{\"permission_mode\":1}", null },
+        .{ "{\"permissions\":[{\"tool\":\"web\",\"tool\":\"read\",\"action\":\"deny\"}]}", .any },
+        .{ "{\"permissions\":[{\"tool\":\"web\",\"action\":\"deny\"}],\"permissions\":[]}", .any },
+    }) |c| {
+        errdefer std.debug.print("{s}\n", .{c[0][0..@min(c[0].len, 100)]});
+        var t = try TestLayers.init("", c[0]);
+        defer t.deinit();
+        var l = try t.load();
+        defer l.deinit();
+        try std.testing.expectEqual(@as(usize, 1), l.warnings.len);
+        if (c[1]) |tool| {
+            for (l.project_rules) |r| {
+                if (r.unclear and r.action == .deny and r.tool == tool) break;
+            } else return error.NoUnclearRule;
+        } else try std.testing.expectEqual(@as(usize, 0), l.project_rules.len);
+    }
+}
+
+test "R3, R22: what is wrong in the user's permissions is an error" {
+    for ([_][2][]const u8{
+        .{ "{\n\"permission_mode\":\"nope\"}", "config.jsonc:2:1 permission_mode: expected ask, accept-edits, auto or full-access" },
+        .{ "{\"permissions\":{}}", "permissions: expected array" },
+        .{ "{\"permissions\":[{\"tool\":\"read\",\"action\":\"ask\"},{\"tool\":\"shell\",\"pattern\":\"a 'b\",\"action\":\"deny\"}]}", "permissions: rule 2: pattern is not one that cx can compare" },
+        .{ "{\"permissions\":[{\"tool\":\"shell\",\"patern\":\"x\",\"action\":\"allow\"}]}", "rule 1: only tool, pattern and action are known" },
+    }) |c| {
+        var t = try TestLayers.init(c[0], "");
+        defer t.deinit();
+        try std.testing.expectError(error.ConfigInvalid, t.load());
+        errdefer std.debug.print("{s}\n", .{lastError()});
+        try std.testing.expect(std.mem.endsWith(u8, lastError(), c[1]));
+    }
+}
```

Create `src/config/permission_rules.zig` with its tests:

```zig
test "fuzz: permission_rules" {
    try std.testing.fuzz({}, struct {
        fn one(_: void, smith: *std.testing.Smith) !void {
            var buf: [2048]u8 = undefined;
            const bytes = buf[0..smith.slice(&buf)];
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            const v = std.json.parseFromSliceLeaky(std.json.Value, a, bytes, .{}) catch return;
            var layer: std.json.Value = .{ .object = .empty };
            try layer.object.put(a, "permissions", v);
            var rules: std.ArrayList(Rule) = .empty;
            var warnings: std.ArrayList([]const u8) = .empty;
            try takeProject(a, &layer, "p", &rules, &warnings);
            try std.testing.expect(layer.object.count() == 0 and rules.items.len <= permissions.max_rules + tools.len);
            for (rules.items) |r| try std.testing.expect(r.action != .allow);
            const n = if (v == .array) v.array.items.len else 1;
            if (n > 0) try std.testing.expect(rules.items.len + warnings.items.len > 0);
        }
    }.one, .{ .corpus = &.{@import("fuzz_seed").slice("[{\"tool\":\"shell\",\"pattern\":\"git push *\",\"action\":\"deny\"},{\"tool\":\"edit\",\"action\":\"ask\"},{\"tool\":\"*\",\"action\":\"allow\"},1]")} });
}
```

Patch `src/fuzz_targets.zig`:

```diff
--- a/src/fuzz_targets.zig
+++ b/src/fuzz_targets.zig
@@ -8,6 +8,7 @@ test {
     _ = @import("auth/jwt.zig");
     _ = @import("auth/github_device.zig");
     _ = @import("config/jsonc.zig");
+    _ = @import("config/permission_rules.zig");
     _ = @import("permissions/permissions_fuzz.zig");
     _ = @import("permissions/store.zig");
     _ = @import("gateway/sse.zig");
```

Patch `tests/fuzz/targets.json`:

```diff
--- a/tests/fuzz/targets.json
+++ b/tests/fuzz/targets.json
@@ -27,5 +27,6 @@
   {"name": "permission_patterns", "module": "cx", "test": "fuzz: permission_patterns", "iterations": 200000},
   {"name": "git_config", "module": "cx", "test": "fuzz: git_config", "iterations": 200000},
   {"name": "git_index", "module": "cx", "test": "fuzz: git_index", "iterations": 200000},
-  {"name": "permission_store", "module": "cx", "test": "fuzz: permission_store", "iterations": 100000}
+  {"name": "permission_store", "module": "cx", "test": "fuzz: permission_store", "iterations": 100000},
+  {"name": "permission_rules", "module": "cx", "test": "fuzz: permission_rules", "iterations": 100000}
 ] }
```

- [ ] **Step 2: Run them to see them fail.**

Run: `task test`
Expected: FAIL to compile, among others with `no field named 'user_rules' in struct 'config.load.Loaded'`.

- [ ] **Step 3: Write the code.**

Write the schema file anew:

```bash
zig build schema
```
Patch `src/config/load.zig`:

```diff
--- a/src/config/load.zig
+++ b/src/config/load.zig
@@ -1,6 +1,8 @@
 const std = @import("std");
 const jsonc = @import("jsonc.zig");
 const types = @import("types.zig");
+const permission_rules = @import("permission_rules.zig");
+const permissions = @import("../permissions/permissions.zig");
 const shared = @import("../shared/shared.zig");
 
 pub const ConfigError = error{ConfigInvalid};
@@ -16,6 +18,9 @@ pub fn lastError() []const u8 {
 pub const Loaded = struct {
     arena: std.heap.ArenaAllocator,
     value: types.Config,
+    /// `permissions` of the user's layers and of the project's, each in the order of the layers.
+    user_rules: []const permissions.Rule,
+    project_rules: []const permissions.Rule,
     warnings: []const []const u8,
     pub fn deinit(self: *Loaded) void {
         self.arena.deinit();
@@ -33,10 +38,11 @@ pub fn load(gpa: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.
     const a = arena.allocator();
     var merged: std.json.Value = .{ .object = .empty };
     var warnings: std.ArrayList([]const u8) = .empty;
+    var rules: Rules = .{};
 
     const home = try shared.paths.cxHome(a, env);
     const user: Layer = .{ .user = env.get("HOME") };
-    try mergeFile(a, io, &merged, try std.fs.path.join(a, &.{ home, "config.jsonc" }), user, &warnings);
+    try mergeFile(a, io, &merged, try std.fs.path.join(a, &.{ home, "config.jsonc" }), user, &rules, &warnings);
 
     const root = try shared.paths.projectRoot(a, io, cwd_abs);
     var dirs: std.ArrayList([]const u8) = .empty;
@@ -48,16 +54,16 @@ pub fn load(gpa: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.
     }
     std.mem.reverse([]const u8, dirs.items);
     for (dirs.items) |dir| {
-        try mergeFile(a, io, &merged, try std.fs.path.join(a, &.{ dir, "cx.jsonc" }), .project, &warnings);
-        try mergeFile(a, io, &merged, try std.fs.path.join(a, &.{ dir, ".cx", "config.jsonc" }), .project, &warnings);
+        try mergeFile(a, io, &merged, try std.fs.path.join(a, &.{ dir, "cx.jsonc" }), .project, &rules, &warnings);
+        try mergeFile(a, io, &merged, try std.fs.path.join(a, &.{ dir, ".cx", "config.jsonc" }), .project, &rules, &warnings);
     }
-    if (env.get("CX_CONFIG_CONTENT")) |content| try mergeText(a, &merged, "CX_CONFIG_CONTENT", content, user, &warnings);
+    if (env.get("CX_CONFIG_CONTENT")) |content| try mergeText(a, &merged, "CX_CONFIG_CONTENT", content, user, &rules, &warnings);
 
     const value = std.json.parseFromValueLeaky(types.Config, a, merged, parse_opts) catch |e| {
         setError("merged config:1:1: {t} (check field types)", .{e});
         return error.ConfigInvalid;
     };
-    return .{ .arena = arena, .value = value, .warnings = warnings.items };
+    return .{ .arena = arena, .value = value, .user_rules = rules.user.items, .project_rules = rules.project.items, .warnings = warnings.items };
 }
 
 /// Where a layer came from. A project layer is repo-sourced data and is sanitized; a
@@ -65,7 +71,12 @@ pub fn load(gpa: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.
 /// against which its `instructions` entries are made absolute.
 const Layer = union(enum) { project, user: ?[]const u8 };
 
-fn mergeFile(a: std.mem.Allocator, io: std.Io, merged: *std.json.Value, path: []const u8, layer: Layer, warnings: *std.ArrayList([]const u8)) !void {
+const Rules = struct {
+    user: std.ArrayList(permissions.Rule) = .empty,
+    project: std.ArrayList(permissions.Rule) = .empty,
+};
+
+fn mergeFile(a: std.mem.Allocator, io: std.Io, merged: *std.json.Value, path: []const u8, layer: Layer, rules: *Rules, warnings: *std.ArrayList([]const u8)) !void {
     const text = shared.regular_file.readAlloc(io, path, a, max_config_bytes) catch |e| switch (e) {
         // NotDir: a regular file named `.cx` means there is no `.cx/config.jsonc`.
         error.FileNotFound, error.NotDir => return,
@@ -80,10 +91,10 @@ fn mergeFile(a: std.mem.Allocator, io: std.Io, merged: *std.json.Value, path: []
             return error.ConfigInvalid;
         },
     };
-    try mergeText(a, merged, path, text, layer, warnings);
+    try mergeText(a, merged, path, text, layer, rules, warnings);
 }
 
-fn mergeText(a: std.mem.Allocator, merged: *std.json.Value, path: []const u8, text: []const u8, layer: Layer, warnings: *std.ArrayList([]const u8)) !void {
+fn mergeText(a: std.mem.Allocator, merged: *std.json.Value, path: []const u8, text: []const u8, layer: Layer, rules: *Rules, warnings: *std.ArrayList([]const u8)) !void {
     // toJson errors carry no position; report them at 1:1.
     const json = jsonc.toJson(a, text) catch |e| {
         setError("{s}:1:1: {t}", .{ path, e });
@@ -92,7 +103,14 @@ fn mergeText(a: std.mem.Allocator, merged: *std.json.Value, path: []const u8, te
     var diag: std.json.Diagnostics = .{};
     var scanner = std.json.Scanner.initCompleteInput(a, json);
     scanner.enableDiagnostics(&diag);
-    var v = std.json.parseFromTokenSourceLeaky(std.json.Value, a, &scanner, .{}) catch |e| {
+    var v = std.json.parseFromTokenSourceLeaky(std.json.Value, a, &scanner, .{}) catch |e| twice: {
+        // A project may not keep cx from starting with a key that is there twice, for example
+        // in `permissions`. What the first one said is lost, so cx asks.
+        if (e == error.DuplicateField and layer == .project) {
+            try permission_rules.unclear(a, &rules.project, .any, path);
+            try warnings.append(a, try std.fmt.allocPrint(a, "{s}: a key is there twice; the last one counts, and cx will ask before every call", .{path}));
+            break :twice try std.json.parseFromSliceLeaky(std.json.Value, a, json, .{ .duplicate_field_behavior = .use_last });
+        }
         setError("{s}:{d}:{d}: {t}", .{ path, diag.getLine(), diag.getColumn(), e });
         return error.ConfigInvalid;
     };
@@ -100,6 +118,18 @@ fn mergeText(a: std.mem.Allocator, merged: *std.json.Value, path: []const u8, te
         setError("{s}:1:1: top level must be an object", .{path});
         return error.ConfigInvalid;
     }
+    switch (layer) {
+        .project => try permission_rules.takeProject(a, &v, path, &rules.project, warnings),
+        .user => {
+            var problem: permission_rules.Problem = .{};
+            permission_rules.takeUser(a, &v, path, &rules.user, &problem) catch |e| {
+                if (e == error.OutOfMemory) return error.OutOfMemory;
+                const pos = keyPosition(a, json, problem.key);
+                setError("{s}:{d}:{d} {s}: {s}", .{ path, pos.line, pos.col, problem.key, problem.text });
+                return error.ConfigInvalid;
+            };
+        },
+    }
     try validateTypes(a, path, json, v);
     try validateLocations(a, path, json, v);
     switch (layer) {
@@ -181,14 +211,10 @@ pub fn mergeValues(a: std.mem.Allocator, base: *std.json.Value, over: std.json.V
 /// Project config is repo-sourced data, never authority. Removes, with one warning each:
 /// `provider.*.apiKey` and `provider.*.headers` (credentials), `provider.*.baseURL`,
 /// `provider.*.location`, and `provider.*.project` (endpoints: a repo could otherwise send
-/// the user's key and prompts to its own host or GCP project), `permission_mode == "full-access"`, `web_fetch.allow_private`, and `instructions`
+/// the user's key and prompts to its own host or GCP project), `web_fetch.allow_private`, and `instructions`
 /// entries that are absolute or escape their base directory via `..`. Only
 /// `<cxHome>/config.jsonc` and `CX_CONFIG_CONTENT` may set these.
 pub fn sanitizeProject(a: std.mem.Allocator, v: *std.json.Value, path: []const u8, warnings: *std.ArrayList([]const u8)) !void {
-    if (v.object.get("permission_mode")) |pm| if (pm == .string and std.mem.eql(u8, pm.string, "full-access")) {
-        _ = v.object.orderedRemove("permission_mode");
-        try warnings.append(a, try std.fmt.allocPrint(a, "{s}: ignored permission_mode \"full-access\" (not allowed in project config)", .{path}));
-    };
     if (v.object.getPtr("provider")) |prov| if (prov.* == .object) {
         var it = prov.object.iterator();
         while (it.next()) |e| if (e.value_ptr.* == .object) {
```

Put this at the top of `src/config/permission_rules.zig`, above the tests:

```zig
//! `permissions` and `permission_mode` of one config layer. They are taken out of the layer
//! before anything else looks at it: what a project writes there can neither allow something
//! nor keep cx from starting. What cx does not understand in a project counts as a "deny"
//! that may match, so that the user is asked.
const std = @import("std");
const permissions = @import("../permissions/permissions.zig");
const shared = @import("../shared/shared.zig");
const Rule = permissions.Rule;

/// For a config error: the key, and what is wrong.
pub const Problem = struct { key: []const u8 = "permissions", text: []const u8 = "" };

const tools = [_]struct { name: []const u8, tool: permissions.RuleTool }{
    .{ .name = "read", .tool = .read },
    .{ .name = "edit", .tool = .edit },
    .{ .name = "shell", .tool = .shell },
    .{ .name = "web", .tool = .web },
    .{ .name = "*", .tool = .any },
};

/// Adds the rules of a user's layer to `rules`.
pub fn takeUser(a: std.mem.Allocator, layer: *std.json.Value, source: []const u8, rules: *std.ArrayList(Rule), problem: *Problem) error{ OutOfMemory, Invalid }!void {
    if (layer.object.get("permission_mode")) |m| if (m == .string and permissions.Mode.parse(m.string) == null) {
        problem.* = .{ .key = "permission_mode", .text = "expected ask, accept-edits, auto or full-access" };
        return error.Invalid;
    };
    const v = (layer.object.fetchOrderedRemove("permissions") orelse return).value;
    if (v != .array) {
        problem.text = "expected array";
        return error.Invalid;
    }
    for (v.array.items, 1..) |item, n| {
        if (n > permissions.max_rules) {
            problem.text = try std.fmt.allocPrint(a, "more than {d} rules", .{permissions.max_rules});
            return error.Invalid;
        }
        var why: []const u8 = "";
        const r = parse(item, source, &why) orelse {
            problem.text = try std.fmt.allocPrint(a, "rule {d}: {s}", .{ n, why });
            return error.Invalid;
        };
        try rules.append(a, r);
    }
}

/// The same for a project's layer, which has no errors, only warnings.
pub fn takeProject(a: std.mem.Allocator, layer: *std.json.Value, source: []const u8, rules: *std.ArrayList(Rule), warnings: *std.ArrayList([]const u8)) error{OutOfMemory}!void {
    if (layer.object.orderedRemove("permission_mode")) try warn(a, warnings, source, "ignored permission_mode (not allowed in project config)", .{});
    const v = (layer.object.fetchOrderedRemove("permissions") orelse return).value;
    if (v != .array) {
        try unclear(a, rules, .any, source);
        return warn(a, warnings, source, "permissions is not a list; cx will ask before every call", .{});
    }
    var allows: usize = 0;
    var broken: usize = 0;
    var first: usize = 0;
    var first_why: []const u8 = "";
    var surplus = false;
    for (v.array.items, 1..) |item, n| {
        if (isAllow(item)) {
            allows += 1;
            continue;
        }
        var why: []const u8 = "";
        const r = parse(item, source, &why);
        if (r != null and count(rules.items) < permissions.max_rules) {
            try rules.append(a, r.?);
            continue;
        }
        if (r != null) surplus = true else {
            broken += 1;
            if (first == 0) {
                first = n;
                first_why = why;
            }
        }
        try unclear(a, rules, if (r) |x| x.tool else toolOf(item) orelse .any, source);
    }
    if (allows > 0) try warn(a, warnings, source, "ignored {d} \"allow\" in permissions (not allowed in project config)", .{allows});
    if (broken > 0) try warn(a, warnings, source, "permissions has {d} rules that cx does not understand (the first is rule {d}: {s}); cx will ask before the calls they could deny", .{ broken, first, first_why });
    if (surplus) try warn(a, warnings, source, "more than {d} permissions in the project; cx will ask before the calls that the others could deny", .{permissions.max_rules});
}

fn warn(a: std.mem.Allocator, warnings: *std.ArrayList([]const u8), source: []const u8, comptime fmt: []const u8, args: anytype) !void {
    try warnings.append(a, try std.fmt.allocPrint(a, "{s}: " ++ fmt, .{source} ++ args));
}

/// The rules that were understood.
fn count(rules: []const Rule) usize {
    var n: usize = 0;
    for (rules) |r| n += @intFromBool(!r.unclear);
    return n;
}

/// One of a kind is enough, which also limits how many there are.
pub fn unclear(a: std.mem.Allocator, rules: *std.ArrayList(Rule), tool: permissions.RuleTool, source: []const u8) !void {
    for (rules.items) |r| if (r.unclear and r.tool == tool) return;
    try rules.append(a, .{ .tool = tool, .action = .deny, .unclear = true, .source = source });
}

fn isAllow(v: std.json.Value) bool {
    if (v != .object) return false;
    const x = v.object.get("action") orelse return false;
    return x == .string and std.mem.eql(u8, x.string, "allow");
}

fn toolOf(v: std.json.Value) ?permissions.RuleTool {
    if (v != .object) return null;
    const x = v.object.get("tool") orelse return null;
    if (x != .string) return null;
    for (tools) |t| if (std.mem.eql(u8, t.name, x.string)) return t.tool;
    return null;
}

fn parse(v: std.json.Value, source: []const u8, why: *[]const u8) ?Rule {
    if (v != .object) {
        why.* = "expected object";
        return null;
    }
    for (v.object.keys()) |k| if (!std.mem.eql(u8, k, "tool") and !std.mem.eql(u8, k, "pattern") and !std.mem.eql(u8, k, "action")) {
        // It may be a misspelled "pattern", without which a rule matches everything.
        why.* = "only tool, pattern and action are known";
        return null;
    };
    const tool = toolOf(v) orelse {
        why.* = "tool must be read, edit, shell, web or *";
        return null;
    };
    const action = act: {
        if (v.object.get("action")) |x| if (x == .string) if (std.meta.stringToEnum(permissions.Decision, x.string)) |d| break :act d;
        why.* = "action must be allow, ask or deny";
        return null;
    };
    var pattern: ?[]const u8 = null;
    if (v.object.get("pattern")) |x| {
        if (x != .string or !permissions.patterns.valid(tool, x.string)) {
            why.* = "pattern is not one that cx can compare";
            return null;
        }
        pattern = x.string;
    }
    return .{ .tool = tool, .pattern = pattern, .action = action, .source = source };
}
```

Patch `src/config/schema.zig`:

```diff
--- a/src/config/schema.zig
+++ b/src/config/schema.zig
@@ -15,6 +15,11 @@ pub fn generate(gpa: std.mem.Allocator) ![]u8 {
 fn writeTypeBody(w: *std.Io.Writer, comptime T: type) !void {
     switch (@typeInfo(T)) {
         .bool => try w.writeAll("\"type\":\"boolean\""),
+        .@"enum" => |e| {
+            try w.writeAll("\"enum\":[");
+            inline for (e.field_names, 0..) |name, i| try w.print("{s}\"{s}\"", .{ if (i > 0) "," else "", name });
+            try w.writeByte(']');
+        },
         .int => try w.writeAll("\"type\":\"integer\",\"minimum\":0"),
         .optional => |o| try writeTypeBody(w, o.child),
         .pointer => |p| if (p.child == u8) try w.writeAll("\"type\":\"string\"") else {
```

Patch `src/config/types.zig`:

```diff
--- a/src/config/types.zig
+++ b/src/config/types.zig
@@ -39,5 +39,16 @@ pub const Config = struct {
     retry: Retry = .{},
     timeouts: Timeouts = .{},
     web_fetch: WebFetch = .{},
+    /// One of `permissions.Mode.names`. Only from the user's layers.
     permission_mode: ?[]const u8 = null,
+    /// For the schema only. Always empty after loading: the rules are in `Loaded`, where the
+    /// user's and the project's are apart.
+    permissions: []const PermissionRule = &.{},
+};
+
+pub const PermissionRule = struct {
+    tool: enum { read, edit, shell, web, @"*" },
+    /// Without it, the rule is for everything the tool does.
+    pattern: ?[]const u8 = null,
+    action: enum { allow, ask, deny },
 };
```

- [ ] **Step 4: Run the tests.**

Run: `task test`
Expected: exit 0, with the tests that start with `R22` and `R3, R22`.

- [ ] **Step 5: Search for inputs that break the parser, and check the schema.**

Run: `zig build fuzz -Dfuzz-target=permission_rules --fuzz=100000 && zig build schema -- --check schema/config.json`
Expected: exit 0.

- [ ] **Step 6: Check everything and commit.**

Run: `task ci`
Expected: exit 0.

```bash
git add -A && git status --short
git commit -m "feat(config): permission rules, and the mode only from the user"
```

### Task 6: Private files: messages, mounts, missing tests

**Implements:** R19, R25, R26, R27

**Files:**
- Modify: `src/agent/loop.zig` (`context`), `src/tools/file_list.zig`, `src/tools/file_tools.zig`, `src/tools/registry.zig`, `src/tools/search/walk.zig` (`readFileNoFollow`, the walk), `src/tools/search_tools.zig`, `src/tools/state_guard.zig`, `src/tools/tool.zig`, `src/tools/tools.zig`
- Test: `src/tools/state_guard.zig`

**Interfaces:**
- Consumes: `Guard`, `Error`, `private_state` in `src/tools/state_guard.zig`; `TestEnv`, `runCanceled` in `src/tools/registry.zig`
- Produces:
  - `src/tools/state_guard.zig`: `pub const Mounts = struct`; `pub fn init(arena: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, mounts: *Mounts) !Guard`; `pub fn realPath(arena: std.mem.Allocator, io: std.Io, abs: []const u8) !?[]const u8`; `pub fn ownerOf(path: []const u8) !?u64`; `pub fn openFolder(path: []const u8) !Dir`. `init` is that of `Guard`
  - `tools.Context.mounts: *Mounts`, `tools.State.mounts: Mounts`; the loop and `TestEnv` pass the pointer
  - `Guard` fails with `error.AccessDenied`, `error.SymLinkLoop` or `error.NameTooLong` when the system gives that error, and with `error.PrivateState` or `error.Undecided` only for what it says

**Know this first:**
- `realPath` gives null when a path cannot be followed. Task 8 counts such a path as outside the project.
- `Mounts` lives as long as the session. Its mutex is also held during the walk over `sessions/`, so that calls that run together wait for one walk.
- Two of the new tests did not exist because the older ones passed without the checks (R27). Step 5 proves that they do not any more.

- [ ] **Step 1: Write the failing tests.**

Patch `src/tools/search_tools.zig`:

```diff
--- a/src/tools/search_tools.zig
+++ b/src/tools/search_tools.zig
@@ -502,7 +504,7 @@ test "grep stops when the regex work budget runs out or the call is cancelled" {
     var re = try regex.compile(std.testing.allocator, "a?a?a?a?a?a?a?a?aaaaaaaaz");
     defer re.deinit(std.testing.allocator);
     var out: std.Io.Writer.Allocating = .init(t.ctx.arena);
-    var guard = try state_guard.Guard.init(t.ctx.arena, t.ctx.io, t.ctx.env);
+    var guard = try state_guard.Guard.init(t.ctx.arena, t.ctx.io, t.ctx.env, t.ctx.mounts);
     var s: Search = .{ .ctx = &t.ctx, .guard = &guard, .re = &re, .fold = false, .max_results = 10, .out = &out.writer, .budget = 1000 };
     defer s.line_buf.deinit(t.ctx.gpa);
     const abs = try std.fs.path.join(t.ctx.arena, &.{ t.root, "a.txt" });
@@ -582,7 +584,7 @@ test "a cancel that meets a file does not skip it" {
             var re = try regex.compile(ctx.gpa, "main");
             defer re.deinit(ctx.gpa);
             var out: std.Io.Writer.Allocating = .init(ctx.arena);
-            var guard = try state_guard.Guard.init(ctx.arena, ctx.io, ctx.env);
+            var guard = try state_guard.Guard.init(ctx.arena, ctx.io, ctx.env, ctx.mounts);
             var s: Search = .{ .ctx = ctx, .guard = &guard, .re = &re, .fold = false, .max_results = 1, .out = &out.writer };
             defer s.line_buf.deinit(ctx.gpa);
             try s.file(try std.fs.path.join(ctx.arena, &.{ ctx.root, "a.txt" }), "a.txt");
```

Patch `src/tools/state_guard.zig`:

```diff
--- a/src/tools/state_guard.zig
+++ b/src/tools/state_guard.zig
@@ -492,9 +566,10 @@ fn realish(arena: std.mem.Allocator, io: std.Io, abs: []const u8) ![]const u8 {
 
 test "private names are sessions, auth.json siblings, auth.lock and the config only" {
     for ([_][]const u8{
-        "auth.json",        "auth.json.12ab.tmp", "auth.lock",      "Auth.Lock",      "sessions",             "Sessions/x/log.jsonl",
-        "config.json",      "Config.JSONC",       "config.jsonc",   "config.jsonc~",  "config.jsonc.bak",     "auth.j\u{17f}on",
-        "auth.loc\u{212a}", "con\u{fb01}g.json",  "se\u{df}ions/x", "se\u{1e9e}ions", "\u{17f}es\u{17f}ions",
+        "auth.json",        "auth.json.12ab.tmp",        "auth.lock",            "Auth.Lock",            "sessions",         "Sessions/x/log.jsonl",
+        "config.json",      "Config.JSONC",              "config.jsonc",         "config.jsonc~",        "config.jsonc.bak", "auth.j\u{17f}on",
+        "permissions.json", "permissions.json.12ab.tmp", "permissions.lock",     "Permi\u{df}ions.json", "auth.loc\u{212a}", "con\u{fb01}g.json",
+        "se\u{df}ions/x",   "se\u{1e9e}ions",            "\u{17f}es\u{17f}ions",
     }) |name| try std.testing.expect(privateName(name));
     for ([_][]const u8{
         "", "AGENTS.md", "cx.jsonc", "sub/auth.lock", "sub/auth.json", "sub/config.jsonc", "sessionsx", "session", "auth.js", "se\u{df}", "se\u{e9}ions",
@@ -1027,7 +1102,7 @@ test "private state made after the guard is recognised" {
     defer t.deinit();
     const io = std.testing.io;
     const a = t.ctx.arena;
-    var guard = try Guard.init(a, io, &t.env);
+    var guard = try Guard.init(a, io, &t.env, &t.mounts);
     const auth = try std.fs.path.join(a, &.{ t.base, "repo/hard" });
     try t.writeProjectFile("hard", "x");
     try std.testing.expect(!try guard.covers(auth));
@@ -1094,3 +1169,148 @@ test "everything is open when no home is known" {
     try expectOpen(t, t.root, "plain.txt");
     try std.testing.expectEqual(chat.ToolStatus.ok, call(t, "read", "{\"path\":\"../home/auth.lock\"}").status);
 }
+
+test "R25: an error of the system is named, and nothing is said about private state" {
+    if (std.posix.system.geteuid() == 0) return error.SkipZigTest; // root reads everything
+    const t = try TestEnv.init(32768);
+    defer t.deinit();
+    const io = std.testing.io;
+    try t.writeProjectFile("closed/x.txt", "x");
+    try t.writeProjectFile("open.txt", "needle\n");
+    try t.tmp.dir.symLink(io, "loop", "repo/loop", .{});
+    var closed = try t.tmp.dir.openDir(io, "repo/closed", .{ .iterate = true });
+    defer closed.close(io);
+    try closed.setPermissions(io, .fromMode(0));
+    defer closed.setPermissions(io, .fromMode(0o700)) catch {};
+    const long: [300]u8 = @splat('a');
+    for ([_][2][]const u8{ .{ "closed/x.txt", "AccessDenied" }, .{ "loop", "SymLinkLoop" }, .{ &long, "NameTooLong" } }) |c| {
+        const r = call(t, "read", try std.fmt.allocPrint(t.ctx.arena, "{{\"path\":\"{s}\"}}", .{c[0]}));
+        errdefer std.debug.print("{s}: {s}\n", .{ c[0], r.content });
+        try std.testing.expect(r.status != .ok);
+        try std.testing.expect(std.mem.indexOf(u8, r.content, c[1]) != null);
+        try std.testing.expect(std.mem.indexOf(u8, r.content, "private state") == null);
+    }
+    const r = call(t, "grep", "{\"pattern\":\"needle\"}");
+    try std.testing.expectEqualStrings("open.txt:1:needle\n", r.content);
+}
+
+test "R26: an answer about a mount is kept for the session until `sessions` changes" {
+    const t = try TestEnv.init(32768);
+    defer t.deinit();
+    const io = std.testing.io;
+    const a = t.ctx.arena;
+    try plantState(t);
+    const sessions = try std.fs.path.join(a, &.{ t.base, "home/sessions" });
+    // As if they were mounted.
+    const in = (try info(cwd, try std.fs.path.join(a, &.{ sessions, "abcd/other" }), true)).?;
+    const out = (try info(cwd, t.root, true)).?;
+    for (0..3) |_| {
+        var g = try Guard.init(a, io, &t.env, &t.mounts); // one for each call
+        const s = (try info(cwd, sessions, true)).?;
+        try std.testing.expect(try g.mountedSession(in.id, s));
+        try std.testing.expect(!try g.mountedSession(out.id, s));
+    }
+    try std.testing.expectEqual(@as(usize, 2), t.mounts.walks);
+    try t.tmp.dir.createDirPath(io, "home/sessions/new");
+    var g = try Guard.init(a, io, &t.env, &t.mounts);
+    try std.testing.expect(!try g.mountedSession(out.id, (try info(cwd, sessions, true)).?));
+    try std.testing.expectEqual(@as(usize, 3), t.mounts.walks);
+}
+
+test "R26: sessions that come and go during the walk do not make it fail" {
+    const t = try TestEnv.init(32768);
+    defer t.deinit();
+    const io = std.testing.io;
+    const a = t.ctx.arena;
+    try plantState(t);
+    const S = struct {
+        fn churn(dir: std.Io.Dir, stop: *std.atomic.Value(bool)) void {
+            while (!stop.load(.seq_cst)) for ([_][]const u8{ "home/sessions/k1/s", "home/sessions/k2/s", "home/sessions/k3/s" }) |path| {
+                dir.createDirPath(std.testing.io, path) catch {};
+                dir.deleteTree(std.testing.io, path[0..16]) catch {};
+            };
+        }
+    };
+    var stop: std.atomic.Value(bool) = .init(false);
+    var fut = try io.concurrent(S.churn, .{ t.tmp.dir, &stop });
+    defer {
+        stop.store(true, .seq_cst);
+        fut.await(io);
+    }
+    const sessions = (try info(cwd, try std.fs.path.join(a, &.{ t.base, "home/sessions" }), true)).?.id;
+    const out = (try info(cwd, t.root, true)).?.id;
+    for (0..500) |_| {
+        var g = try Guard.init(a, io, &t.env, &t.mounts);
+        try std.testing.expect(!try g.inSessions(out, sessions));
+    }
+}
+
+test "R26: with the project mounted apart from CX_HOME, only the first read walks the sessions" {
+    if (!is_linux) return error.SkipZigTest;
+    const t = try TestEnv.init(32768);
+    defer t.deinit();
+    try plantState(t);
+    try t.writeProjectFile("seen.txt", "x\n");
+    const other = aliasOf(t, .bind, t.root) catch return error.SkipZigTest;
+    defer unbind(t, .bind, other);
+    const args = try std.fmt.allocPrint(t.ctx.arena, "{{\"path\":\"{s}/seen.txt\"}}", .{other});
+    try std.testing.expectEqual(chat.ToolStatus.ok, call(t, "read", args).status);
+    const first = t.mounts.walks;
+    try std.testing.expect(first > 0);
+    for (0..3) |_| try std.testing.expectEqual(chat.ToolStatus.ok, call(t, "read", args).status);
+    try std.testing.expectEqual(first, t.mounts.walks);
+}
+
+test "realPath: null only when the system does not let it be followed" {
+    const t = try TestEnv.init(32768);
+    defer t.deinit();
+    const io = std.testing.io;
+    const a = t.ctx.arena;
+    try t.writeProjectFile("a/x", "");
+    try t.tmp.dir.symLink(io, "a", "repo/b", .{});
+    try t.tmp.dir.symLink(io, "a/new", "repo/c", .{});
+    try t.tmp.dir.symLink(io, "loop", "repo/loop", .{});
+    for ([_][2][]const u8{ .{ "b/x", "a/x" }, .{ "b/y/z", "a/y/z" }, .{ "c", "a/new" }, .{ "a/x/y", "a/x/y" } }) |c|
+        try std.testing.expectEqualStrings(try std.fs.path.join(a, &.{ t.root, c[1] }), (try realPath(a, io, try std.fs.path.join(a, &.{ t.root, c[0] }))).?);
+    try std.testing.expectEqual(null, try realPath(a, io, try std.fs.path.join(a, &.{ t.root, "loop/x" })));
+}
+
+test "R27: an opened file is judged by what it is, not by its name" {
+    const t = try TestEnv.init(32768);
+    defer t.deinit();
+    try plantState(t);
+    const io = std.testing.io;
+    const a = t.ctx.arena;
+    try t.tmp.dir.hardLink("home/auth.json", t.tmp.dir, "repo/h", io, .{});
+    for ([_][]const u8{ "repo/h", "home/auth.json" }) |rel| {
+        const abs = try std.fs.path.join(a, &.{ t.base, rel });
+        var guard = try Guard.init(a, io, &t.env, t.ctx.mounts);
+        {
+            const file = try std.Io.Dir.openFileAbsolute(io, abs, .{});
+            defer file.close(io);
+            try std.testing.expectError(error.PrivateState, guard.checkOpened(file));
+        }
+        // As `grep` reads a file that it found.
+        try std.testing.expectError(error.PrivateState, @import("search/walk.zig").readFileNoFollow(io, abs, a, 1 << 20, &guard));
+    }
+}
+
+test "R27: a cancel that meets a check is passed on" {
+    const t = try TestEnv.init(32768);
+    defer t.deinit();
+    try plantState(t);
+    try t.writeProjectFile("f", "x");
+    const S = struct {
+        fn opened(guard: *Guard, file: std.Io.File) anyerror!void {
+            return guard.checkOpened(file);
+        }
+        fn path(arena: std.mem.Allocator, abs: []const u8) anyerror!void {
+            _ = try realPath(arena, std.testing.io, abs);
+        }
+    };
+    const file = try t.tmp.dir.openFile(t.ctx.io, "repo/f", .{});
+    defer file.close(t.ctx.io);
+    var guard = try Guard.init(t.ctx.arena, t.ctx.io, &t.env, t.ctx.mounts);
+    try std.testing.expectError(error.Canceled, registry.runCanceled(S.opened, .{ &guard, file }));
+    try std.testing.expectError(error.Canceled, registry.runCanceled(S.path, .{ t.ctx.arena, "/nowhere/at/all" }));
+}
```

Patch `src/tools/tools.zig`:

```diff
--- a/src/tools/tools.zig
+++ b/src/tools/tools.zig
@@ -38,6 +38,7 @@ pub const State = struct {
     todos: TodoList,
     shells: ShellJobs,
     fetches: FetchJobs,
+    mounts: tool.Mounts = .{},
 
     pub fn init(gpa: std.mem.Allocator) State {
         return .{
```

- [ ] **Step 2: Run them to see them fail.**

Run: `task test`
Expected: FAIL to compile, among others with `src/tools/state_guard.zig: error: use of undeclared identifier 'realPath'` and `expected 3 argument(s), found 4`.

- [ ] **Step 3: Write the code.**

Patch `src/agent/loop.zig`:

```diff
--- a/src/agent/loop.zig
+++ b/src/agent/loop.zig
@@ -387,6 +387,7 @@ fn context(t: *Turn, arena: std.mem.Allocator) tools.Context {
         .net = t.net,
         .shells = &t.tool_state.shells,
         .fetches = &t.tool_state.fetches,
+        .mounts = &t.tool_state.mounts,
         .asker = t.surface.asker,
     };
 }
```

Patch `src/tools/file_list.zig`:

```diff
--- a/src/tools/file_list.zig
+++ b/src/tools/file_list.zig
@@ -10,7 +10,8 @@ pub const max_path_bytes = 8 << 20;
 /// Paths as a tool call from `cwd` would name them, in the order of the walk, at most
 /// `max_files` and `max_path_bytes`. Ends early when `cancel` is set. All memory is `arena`'s.
 pub fn projectFiles(arena: std.mem.Allocator, gpa: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, root: []const u8, cwd: []const u8, cancel: *const std.atomic.Value(bool)) ![]const []const u8 {
-    var guard = try state_guard.Guard.init(arena, io, env);
+    var mounts: state_guard.Mounts = .{};
+    var guard = try state_guard.Guard.init(arena, io, env, &mounts);
     var w = walk.Walker.init(arena, gpa, io, root, "");
     w.guard = &guard;
     w.cancel = cancel;
```

Patch `src/tools/file_tools.zig`:

```diff
--- a/src/tools/file_tools.zig
+++ b/src/tools/file_tools.zig
@@ -40,7 +40,7 @@ pub fn resolve(ctx: *Context, path: []const u8) ![]const u8 {
         try std.fs.path.resolvePosix(ctx.arena, &.{ ctx.root, path });
     if (out.len > std.Io.Dir.max_path_bytes)
         return tool.invalid(ctx, "invalid arguments: path is longer than {d} bytes", .{std.Io.Dir.max_path_bytes});
-    var guard = try state_guard.Guard.init(ctx.arena, ctx.io, ctx.env);
+    var guard = try state_guard.Guard.init(ctx.arena, ctx.io, ctx.env, ctx.mounts);
     if (guard.covers(out) catch |e| return refusePrivate(ctx, path, e)) return refusePrivate(ctx, path, error.PrivateState);
     return out;
 }
@@ -60,7 +60,7 @@ pub fn refusePrivate(ctx: *Context, path: []const u8, e: anyerror) anyerror {
 pub fn open(ctx: *Context, abs: []const u8, path: []const u8) !std.Io.File {
     const file = try regular_file.open(ctx.io, abs, .{});
     errdefer file.close(ctx.io);
-    var guard = try state_guard.Guard.init(ctx.arena, ctx.io, ctx.env);
+    var guard = try state_guard.Guard.init(ctx.arena, ctx.io, ctx.env, ctx.mounts);
     guard.checkOpened(file) catch |e| return refusePrivate(ctx, path, e);
     return file;
 }
@@ -146,7 +146,7 @@ pub fn writeFileAtomic(ctx: *Context, abs_path: []const u8, data: []const u8) !v
 fn openTarget(ctx: *Context, dir_path: []const u8, base: []const u8, path: []const u8) !std.Io.Dir {
     const dir = try state_guard.openFolder(dir_path);
     errdefer dir.close(ctx.io);
-    var guard = try state_guard.Guard.init(ctx.arena, ctx.io, ctx.env);
+    var guard = try state_guard.Guard.init(ctx.arena, ctx.io, ctx.env, ctx.mounts);
     guard.checkTarget(dir, base) catch |e| return refusePrivate(ctx, path, e);
     return dir;
 }
```

Patch `src/tools/registry.zig`:

```diff
--- a/src/tools/registry.zig
+++ b/src/tools/registry.zig
@@ -167,6 +167,7 @@ pub const TestEnv = struct {
     todos: TodoList,
     shells: ShellJobs,
     fetches: FetchJobs,
+    mounts: tool_mod.Mounts,
     net: shared.net.Client,
     cancel: std.atomic.Value(bool),
     ctx: Context,
@@ -203,6 +204,7 @@ pub const TestEnv = struct {
         t.todos = .{ .arena = std.heap.ArenaAllocator.init(gpa) };
         t.shells = ShellJobs.init(gpa);
         t.fetches = FetchJobs.init(gpa);
+        t.mounts = .{};
         t.net = try shared.net.Client.init(gpa, io, &t.env);
         t.cancel = std.atomic.Value(bool).init(false);
         t.ctx = .{
@@ -219,6 +221,7 @@ pub const TestEnv = struct {
             .net = &t.net,
             .shells = &t.shells,
             .fetches = &t.fetches,
+            .mounts = &t.mounts,
             .asker = null,
         };
         return t;
```

Patch `src/tools/search/walk.zig`:

```diff
--- a/src/tools/search/walk.zig
+++ b/src/tools/search/walk.zig
@@ -65,6 +65,8 @@ pub const Walker = struct {
     guard: ?*state_guard.Guard = null,
     /// An entry was skipped because `guard` hides it.
     skipped_private: bool = false,
+    /// An entry was skipped because `guard` could not tell whether it is private.
+    skipped_unknown: bool = false,
 
     stack: std.ArrayList(Frame) = .empty,
     lists: std.ArrayList(*const ignore.PatternList) = .empty,
@@ -204,8 +206,13 @@ pub const Walker = struct {
             };
             defer dir.close(self.io);
             const in = if (self.guard) |g| g.folder(dir) catch |e| switch (e) {
-                error.Undecided => state_guard.Folder{ .private = true },
-                else => return e,
+                error.OutOfMemory, error.Canceled => return e,
+                error.Undecided => {
+                    self.skipped_unknown = true;
+                    self.lists.shrinkRetainingCapacity(ignore_len);
+                    return false;
+                },
+                else => break :list, // unreadable
             } else state_guard.Folder{};
             if (in.private) {
                 self.skipped_private = true;
@@ -238,8 +245,12 @@ pub const Walker = struct {
                     else => continue, // symlinks, devices, pipes, sockets
                 };
                 const private = if (self.guard) |g| g.hides(dir, in, e, kind == .file) catch |err| switch (err) {
-                    error.Undecided => true,
-                    else => return err,
+                    error.OutOfMemory, error.Canceled => return err,
+                    error.Undecided => {
+                        self.skipped_unknown = true;
+                        continue;
+                    },
+                    else => continue, // unreadable
                 } else false;
                 try children.append(self.arena, .{ .name = try self.arena.dupe(u8, e.name), .kind = kind, .private = private });
             }
```

Patch `src/tools/search_tools.zig`:

```diff
--- a/src/tools/search_tools.zig
+++ b/src/tools/search_tools.zig
@@ -138,7 +138,7 @@ fn globWith(ctx: *Context, args: std.json.Value, limits: Limits) anyerror!Output
     if (st.kind != .directory) return file_tools.failed(ctx, "{s} is not a directory", .{shown_path});
     const base = baseOf(ctx, abs);
 
-    var guard = try state_guard.Guard.init(ctx.arena, ctx.io, ctx.env);
+    var guard = try state_guard.Guard.init(ctx.arena, ctx.io, ctx.env, ctx.mounts);
     var w = walk.Walker.init(ctx.arena, ctx.gpa, ctx.io, base.walk_root, base.sub);
     w.cancel = ctx.cancel;
     w.max_ignore_work = limits.ignore_work;
@@ -181,6 +181,7 @@ fn walkNotes(wr: *std.Io.Writer, w: *const walk.Walker) !void {
 
 /// Why a walk ended early or left entries out, if it did.
 fn limitNotes(wr: *std.Io.Writer, w: *const walk.Walker) !void {
+    if (w.skipped_unknown) try wr.writeAll("[skipped what could not be checked]\n");
     if (w.skipped_private) try wr.writeAll("[skipped " ++ state_guard.explained ++ "]\n");
     if (w.ignore_limit) {
         try wr.writeAll("[stopped: .gitignore matching limit reached; narrow the path]\n");
@@ -345,7 +346,7 @@ fn grepWith(ctx: *Context, args: std.json.Value, limits: Limits) anyerror!Output
     };
 
     var out: std.Io.Writer.Allocating = .init(ctx.arena);
-    var guard = try state_guard.Guard.init(ctx.arena, ctx.io, ctx.env);
+    var guard = try state_guard.Guard.init(ctx.arena, ctx.io, ctx.env, ctx.mounts);
     var s: Search = .{ .ctx = ctx, .guard = &guard, .re = &re, .fold = a.case_insensitive, .max_results = @intCast(max_results), .out = &out.writer, .budget = limits.regex_work };
     var gm: GlobMeter = .{ .limit = limits.glob_work };
     defer s.line_buf.deinit(ctx.gpa);
@@ -364,7 +365,8 @@ fn grepWith(ctx: *Context, args: std.json.Value, limits: Limits) anyerror!Output
                 continue;
             };
             s.file(e.abs, display(base, e)) catch |err| switch (err) {
-                error.PrivateState, error.Undecided => w.?.skipped_private = true,
+                error.PrivateState => w.?.skipped_private = true,
+                error.Undecided => w.?.skipped_unknown = true,
                 else => return err,
             };
             if (s.done()) break;
```

Patch `src/tools/state_guard.zig`:

```diff
--- a/src/tools/state_guard.zig
+++ b/src/tools/state_guard.zig
@@ -1,5 +1,6 @@
 //! Keeps tools out of cx's own private state under CX_HOME: the credential store
-//! (`auth.json`, its temp siblings, and `auth.lock`), the user's config, which can hold API
+//! (`auth.json`, its temp siblings, and `auth.lock`), the approvals of projects
+//! (`permissions.json` with the same siblings), the user's config, which can hold API
 //! keys (`config.jsonc`, every other name that starts with `config.json`, and the file that
 //! `config.jsonc` links to), and every session's logs and blobs (`sessions/`). Also out of
 //! the environment of processes (`/proc/<pid>/environ` on Linux), which holds API keys too.
@@ -10,8 +11,9 @@
 //! `read` is auto-allowed, so without this an instruction planted in a repo could pull
 //! secrets or other sessions' prompts into the conversation (AGENTS.md: secrets never
 //! reach sessions). The current session's oversized outputs stay reachable through
-//! `read_tool_result` handles, which never take a path. `shell` is not covered: every
-//! command needs the user's approval (or `--yes`).
+//! `read_tool_result` handles, which never take a path. `shell` opens files itself, where no
+//! guard can stop it: a command that names private state counts as dangerous instead, so it is
+//! never read-only and always asks (`targets.zig`).
 //!
 //! Files and folders are recognised by device and inode, not by the text of a path: a system
 //! has several names for one file (`/System/Volumes/Data/...`, `/.nofollow/...` and
@@ -21,7 +23,7 @@
 //! or when it is one of the private files under another name. `covers` judges a path before
 //! use, also one that does not exist yet; `checkOpened` judges the file that was opened, and
 //! `checkTarget` a name in the opened folder that is written to. What cannot be judged is
-//! refused (`error.Undecided`). Not recognised: hard links to files in `sessions/`.
+//! refused: with the error of the system, or `error.Undecided`. Not recognised: hard links to files in `sessions/`.
 const std = @import("std");
 const builtin = @import("builtin");
 const shared = @import("../shared/shared.zig");
@@ -44,8 +46,6 @@ const ups = shared.text.repeat("../", max_depth);
 const max_known_files = 1024;
 /// Most entries of `sessions/` compared with something that is mounted elsewhere.
 const max_session_entries = 200_000;
-/// Most answers to that remembered.
-const max_mounts = 64;
 
 pub const Error = error{
     PrivateState,
@@ -53,6 +53,33 @@ pub const Error = error{
     Undecided,
 };
 
+/// Why the system does not let a path be looked at.
+const SystemError = error{ AccessDenied, SymLinkLoop, NameTooLong };
+
+/// Whether something that is mounted is in `sessions`, as far as it was worked out. Lives as
+/// long as a session: the answer needs a walk over all of `sessions`.
+pub const Mounts = struct {
+    mutex: std.Io.Mutex = .init,
+    known: [64]Known = undefined,
+    len: usize = 0,
+    next: usize = 0,
+    /// How often `sessions` was walked, for tests.
+    walks: usize = 0,
+
+    const Known = struct { id: Id, sessions: Id, mtime: i128, private: bool };
+
+    fn find(self: *const Mounts, id: Id, sessions: Info) ?bool {
+        for (self.known[0..self.len]) |k| if (k.id.is(id) and k.sessions.is(sessions.id) and k.mtime == sessions.mtime) return k.private;
+        return null;
+    }
+
+    fn add(self: *Mounts, k: Known) void {
+        self.known[self.next] = k;
+        self.next = (self.next + 1) % self.known.len;
+        self.len = @max(self.len, if (self.next == 0) self.known.len else self.next);
+    }
+};
+
 const Id = struct {
     dev: u64,
     ino: u64,
@@ -66,6 +93,7 @@ const Info = struct {
     id: Id,
     kind: enum { folder, link, other },
     nlink: u64,
+    uid: u64,
     mtime: i128,
     /// Linux: something is mounted here, so `..` does not lead to where it really is.
     mounted: bool = false,
@@ -73,18 +101,21 @@ const Info = struct {
 
 /// What `path`, relative to the folder `dir`, is; `dir` itself when `path` is empty. Null when
 /// it does not exist. Asks the system itself because `std.Io.File.Stat` has no device.
-fn info(dir: std.posix.fd_t, path: []const u8, follow: bool) error{Undecided}!?Info {
-    const name = std.posix.toPosixPath(path) catch return error.Undecided;
+fn info(dir: std.posix.fd_t, path: []const u8, through: bool) (SystemError || error{Undecided})!?Info {
+    const name = std.posix.toPosixPath(path) catch return error.NameTooLong;
     while (true) {
         var st: if (is_linux) linux.Statx else std.c.Stat = undefined;
-        const err = if (is_linux) linux.errno(linux.statx(dir, &name, linux.AT.NO_AUTOMOUNT | @as(u32, if (path.len == 0) linux.AT.EMPTY_PATH else if (follow) 0 else linux.AT.SYMLINK_NOFOLLOW), linux.STATX.BASIC_STATS, &st)) else std.posix.errno(if (path.len == 0)
+        const err = if (is_linux) linux.errno(linux.statx(dir, &name, linux.AT.NO_AUTOMOUNT | @as(u32, if (path.len == 0) linux.AT.EMPTY_PATH else if (through) 0 else linux.AT.SYMLINK_NOFOLLOW), linux.STATX.BASIC_STATS, &st)) else std.posix.errno(if (path.len == 0)
             std.c.fstat(dir, &st)
         else
-            std.c.fstatat(dir, &name, &st, if (follow) 0 else std.posix.AT.SYMLINK_NOFOLLOW));
+            std.c.fstatat(dir, &name, &st, if (through) 0 else std.posix.AT.SYMLINK_NOFOLLOW));
         switch (err) {
             .SUCCESS => {},
             .INTR => continue,
             .NOENT, .NOTDIR => return null,
+            .ACCES, .PERM => return error.AccessDenied,
+            .LOOP => return error.SymLinkLoop,
+            .NAMETOOLONG => return error.NameTooLong,
             else => return error.Undecided,
         }
         const mode: std.posix.mode_t = st.mode;
@@ -93,6 +124,7 @@ fn info(dir: std.posix.fd_t, path: []const u8, follow: bool) error{Undecided}!?I
             .id = if (is_linux) .{ .dev = @as(u64, st.dev_major) << 32 | st.dev_minor, .ino = st.ino } else .{ .dev = @as(u32, @bitCast(st.dev)), .ino = st.ino },
             .kind = if (std.posix.S.ISDIR(mode)) .folder else if (std.posix.S.ISLNK(mode)) .link else .other,
             .nlink = st.nlink,
+            .uid = st.uid,
             .mtime = @as(i128, mtime.sec) * std.time.ns_per_s + mtime.nsec,
             // STATX_ATTR_MOUNT_ROOT; the fields of `linux.STATX_ATTR` are not where the kernel has them.
             .mounted = is_linux and @as(u64, @bitCast(st.attributes)) & 0x2000 != 0,
@@ -100,6 +132,11 @@ fn info(dir: std.posix.fd_t, path: []const u8, follow: bool) error{Undecided}!?I
     }
 }
 
+/// The id of the user who owns what is at `path`; null when it does not exist.
+pub fn ownerOf(path: []const u8) !?u64 {
+    return if (try info(cwd, path, true)) |f| f.uid else null;
+}
+
 /// Opens a folder only to reach names in it, which needs no right to list it.
 pub fn openFolder(path: []const u8) !Dir {
     const search: u32 = 0x40000000; // O_SEARCH of macOS is this and O_DIRECTORY
@@ -144,8 +181,7 @@ pub const Guard = struct {
     linked: bool = false,
     listed: ?Info = null,
     config_id: ?Id = null,
-    /// Answers of `mountedSession`, so that a walk in something mounted asks once.
-    mounts: std.ArrayList(struct { id: Id, private: bool }) = .empty,
+    mounts: *Mounts,
     /// Folders that `folder` lately found not to be in `sessions`: in a walk the one above is.
     outside: [32]Id = @splat(.{ .dev = 0, .ino = 0 }),
     outside_next: usize = 0,
@@ -153,10 +189,10 @@ pub const Guard = struct {
     last: ?Folder = null,
     last_path: std.ArrayList(u8) = .empty,
 
-    /// Everything lives in `arena`.
-    pub fn init(arena: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map) !Guard {
+    /// Everything lives in `arena`, but `mounts`.
+    pub fn init(arena: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, mounts: *Mounts) !Guard {
         const raw = shared.paths.cxHome(arena, env) catch |e| switch (e) {
-            error.NoHome => return .{ .arena = arena, .io = io },
+            error.NoHome => return .{ .arena = arena, .io = io, .mounts = mounts },
             else => |x| return x,
         };
         const home = if (std.fs.path.isAbsolutePosix(raw))
@@ -166,6 +202,7 @@ pub const Guard = struct {
         return .{
             .arena = arena,
             .io = io,
+            .mounts = mounts,
             .home = home,
             .sessions = try std.fs.path.join(arena, &.{ home, "sessions" }),
             .config = try std.fs.path.join(arena, &.{ home, "config.jsonc" }),
@@ -201,7 +238,7 @@ pub const Guard = struct {
             if (try self.coversFile(found)) return true;
             part = std.fs.path.dirnamePosix(part) orelse return error.Undecided;
         }
-        const dir = openFolder(part) catch return error.Undecided;
+        const dir = openFolder(part) catch |e| return undecided(e);
         defer dir.close(self.io);
         return self.coversName(dir, std.mem.trimStart(u8, path[part.len..], "/"));
     }
@@ -247,7 +284,7 @@ pub const Guard = struct {
         var at = here;
         for (1..max_depth) |n| {
             if (at.id.is(sessions.id)) out.private = true;
-            if (at.mounted and !at.id.is(root.id) and try self.mountedSession(at.id, sessions.id)) out.private = true;
+            if (at.mounted and !at.id.is(root.id) and try self.mountedSession(at.id, sessions)) out.private = true;
             if (out.private) return out;
             for (self.outside) |o| if (o.is(at.id)) return self.isOutside(here.id, out);
             const up = try info(dir.handle, ups[0 .. 3 * n], true) orelse return error.Undecided;
@@ -268,7 +305,7 @@ pub const Guard = struct {
     fn coversFile(self: *Guard, f: Info) !bool {
         if (try self.refresh(f.id)) return true;
         if (self.config_id) |c| if (c.is(f.id)) return true;
-        if (f.mounted) if (try info(cwd, self.sessions, true)) |s| return self.mountedSession(f.id, s.id);
+        if (f.mounted) if (try info(cwd, self.sessions, true)) |s| return self.mountedSession(f.id, s);
         return false;
     }
 
@@ -297,14 +334,14 @@ pub const Guard = struct {
         while (it.next(self.io) catch |e| return undecided(e)) |entry| {
             if (!privateName(entry.name)) continue;
             // A link, and what it leads to.
-            for ([_]bool{ false, true }) |follow| {
-                const f = info(dir.handle, entry.name, follow) catch |e| if (follow) continue else return e;
+            for ([_]bool{ false, true }) |through| {
+                const f = info(dir.handle, entry.name, through) catch |e| if (through) continue else return e;
                 if (f == null or f.?.kind == .folder) continue;
                 if (id != null and f.?.id.is(id.?)) found = true;
                 if (self.known.items.len < max_known_files) {
                     try self.known.append(self.arena, f.?.id);
                 } else self.known_all = false;
-                if (!follow and f.?.kind != .link) break;
+                if (!through and f.?.kind != .link) break;
                 self.linked = true;
             }
         }
@@ -312,17 +349,20 @@ pub const Guard = struct {
     }
 
     /// Whether `id`, which is mounted somewhere, is in `sessions`. There `..` does not tell.
-    fn mountedSession(self: *Guard, id: Id, sessions: Id) !bool {
-        if (id.dev != sessions.dev) return false;
-        for (self.mounts.items) |m| if (m.id.is(id)) return m.private;
-        const private = try self.inSessions(id, sessions);
-        if (self.mounts.items.len < max_mounts) try self.mounts.append(self.arena, .{ .id = id, .private = private });
+    fn mountedSession(self: *Guard, id: Id, sessions: Info) !bool {
+        if (id.dev != sessions.id.dev) return false;
+        // Also held during the walk, so that calls that run together wait for one.
+        try self.mounts.mutex.lock(self.io);
+        defer self.mounts.mutex.unlock(self.io);
+        if (self.mounts.find(id, sessions)) |private| return private;
+        const private = try self.inSessions(id, sessions.id);
+        self.mounts.add(.{ .id = id, .sessions = sessions.id, .mtime = sessions.mtime, .private = private });
         return private;
     }
 
     fn inSessions(self: *Guard, id: Id, sessions: Id) !bool {
         // Usually the mount that CX_HOME is on.
-        const top = openFolder(self.sessions) catch return error.Undecided;
+        const top = openFolder(self.sessions) catch |e| return undecided(e);
         defer top.close(self.io);
         var above = sessions;
         for (1..max_depth) |n| {
@@ -333,11 +373,20 @@ pub const Guard = struct {
         }
         var dir = Dir.cwd().openDir(self.io, self.sessions, .{ .iterate = true }) catch |e| return undecided(e);
         defer dir.close(self.io);
-        var it = try dir.walk(self.arena);
-        defer it.deinit();
+        self.mounts.walks += 1;
+        var it = try dir.walkSelectively(self.arena);
+        defer {
+            while (it.stack.items.len > 1) it.leave(self.io);
+            it.deinit();
+        }
         for (0..max_session_entries) |_| {
-            const entry = (it.next(self.io) catch |e| return undecided(e)) orelse return false;
+            // Another cx can delete a session meanwhile.
+            const entry = (it.next(self.io) catch |e| if (e == error.FileNotFound) continue else return undecided(e)) orelse return false;
             if (try info(entry.dir.handle, entry.basename, false)) |f| if (f.id.is(id)) return true;
+            it.enter(self.io, entry) catch |e| switch (e) {
+                error.FileNotFound, error.NotDir => {},
+                else => return undecided(e),
+            };
         }
         return error.Undecided;
     }
@@ -360,7 +409,7 @@ pub const Guard = struct {
         }
         if (self.last == null or !std.mem.eql(u8, self.last_path.items, dir_path)) {
             self.last = null;
-            const dir = openFolder(dir_path) catch return error.Undecided;
+            const dir = openFolder(dir_path) catch |e| return undecided(e);
             defer dir.close(self.io);
             const of = try self.folder(dir);
             self.last_path.clearRetainingCapacity();
@@ -400,8 +449,15 @@ pub const Guard = struct {
 };
 
 /// What an error of `std.Io` means for a check.
-fn undecided(e: anyerror) error{ Canceled, Undecided } {
-    return if (e == error.Canceled) error.Canceled else error.Undecided;
+fn undecided(e: anyerror) (SystemError || error{ Canceled, OutOfMemory, Undecided }) {
+    return switch (e) {
+        error.Canceled => error.Canceled,
+        error.OutOfMemory => error.OutOfMemory,
+        error.AccessDenied, error.PermissionDenied => error.AccessDenied,
+        error.SymLinkLoop => error.SymLinkLoop,
+        error.NameTooLong => error.NameTooLong,
+        else => error.Undecided,
+    };
 }
 
 /// True for `/proc/<pid>/environ` and `/proc/<pid>/task/<tid>/environ`.
@@ -417,12 +473,12 @@ fn isEnviron(path: []const u8) bool {
     return std.mem.eql(u8, name, "environ") and parts.next() == null;
 }
 
-/// True when `rest`, a path below CX_HOME, is `sessions[/...]`, `auth.json*`, `auth.lock*` or
-/// `config.json*`.
+/// True when `rest`, a path below CX_HOME, is `sessions[/...]` or starts with one of the names
+/// of private files.
 fn privateName(rest: []const u8) bool {
     if (afterFold(rest, "sessions")) |after| if (after.len == 0 or after[0] == '/') return true;
     if (std.mem.indexOfScalar(u8, rest, '/') != null) return false;
-    for ([_][]const u8{ "auth.json", "auth.lock", "config.json" }) |name| if (afterFold(rest, name) != null) return true;
+    for ([_][]const u8{ "auth.json", "auth.lock", "config.json", "permissions.json", "permissions.lock" }) |name| if (afterFold(rest, name) != null) return true;
     return false;
 }
 
@@ -464,8 +520,21 @@ const Fold = struct {
 };
 
 /// The real path of the absolute `abs`: symlinks resolved for the part that exists, the
-/// rest appended as written. Dangling links are followed (at most `max_link_hops`).
+/// rest appended as written. Null when the system does not let it be followed.
+pub fn realPath(arena: std.mem.Allocator, io: std.Io, abs: []const u8) !?[]const u8 {
+    var sure = true;
+    const real = try follow(arena, io, abs, &sure);
+    return if (sure) real else null;
+}
+
 fn realish(arena: std.mem.Allocator, io: std.Io, abs: []const u8) ![]const u8 {
+    var sure = true;
+    return follow(arena, io, abs, &sure);
+}
+
+/// `sure`: cleared when something else than a missing name kept it from being resolved.
+/// Dangling links are followed (at most `max_link_hops`).
+fn follow(arena: std.mem.Allocator, io: std.Io, abs: []const u8, sure: *bool) ![]const u8 {
     var path = abs;
     var tail: []const u8 = "";
     var hops: usize = 0;
@@ -475,11 +544,16 @@ fn realish(arena: std.mem.Allocator, io: std.Io, abs: []const u8) ![]const u8 {
             return if (tail.len == 0) r else try std.fs.path.join(arena, &.{ r, tail });
         } else |e| switch (e) {
             error.OutOfMemory, error.Canceled => return e,
-            else => {},
+            error.FileNotFound, error.NotDir => {},
+            else => sure.* = false,
         }
         const dir = std.fs.path.dirnamePosix(path) orelse
             return if (tail.len == 0) path else try std.fs.path.join(arena, &.{ path, tail });
-        if (hops < max_link_hops) if (std.Io.Dir.readLinkAbsolute(io, path, &buf)) |n| {
+        if (std.Io.Dir.readLinkAbsolute(io, path, &buf)) |n| {
+            if (hops == max_link_hops) {
+                sure.* = false;
+                return abs;
+            }
             hops += 1;
             path = try std.fs.path.resolvePosix(arena, &.{ dir, buf[0..n] });
             continue;
```

Patch `src/tools/tool.zig`:

```diff
--- a/src/tools/tool.zig
+++ b/src/tools/tool.zig
@@ -11,6 +11,7 @@ const chat = shared.chat;
 pub const ReadTracker = @import("read_tracker.zig").ReadTracker;
 pub const ShellJobs = @import("shell_jobs.zig").ShellJobs;
 pub const FetchJobs = @import("fetch_jobs.zig").FetchJobs;
+pub const Mounts = @import("state_guard.zig").Mounts;
 
 /// Asks the interactive user a question. The asker owns the answer it returns, which is valid
 /// only until it is asked again: a tool copies it before it returns. An asker that returns an
@@ -50,6 +51,7 @@ pub const Context = struct {
     net: *shared.net.Client,
     shells: *ShellJobs,
     fetches: *FetchJobs,
+    mounts: *Mounts,
     asker: ?Asker,
     /// Set by `Registry.execute` when the tool ended with `error.Canceled`, and by a tool that
     /// got it and returns a result all the same: the task that ran it was cancelled, and
```

- [ ] **Step 4: Run the tests.**

Run: `task test`
Expected: exit 0. On Linux as root, or where `mount --bind` is allowed, also `R26: with the project mounted apart from CX_HOME, only the first read walks the sessions`; elsewhere it is skipped.

- [ ] **Step 5: Remove each check once and see its test fail (R27).**

Make each change below alone, run `zig build test -Dtest-filter="tools." --summary all`, and undo it with `git checkout -p` or by hand. This is what it printed when the plan was written:

| Change | Output |
|---|---|
| `src/tools/search/walk.zig` `readFileNoFollow`: `g.checkOpened(file)` only `if (g.home.len == 0)` | `error: 'tools.state_guard.test.R27: an opened file is judged by what it is, not by its name' failed:` · 208/212 tests passed (3 skipped, 1 failed) |
| `Guard.checkOpened`: without `or f.nlink > 1` | the same test fails · 208/212 tests passed (3 skipped, 1 failed) |
| `undecided`: without the line `error.Canceled => error.Canceled,` | `error: 'tools.state_guard.test.R27: a cancel that meets a check is passed on' failed:` · 208/212 tests passed (3 skipped, 1 failed) |
| `follow`: `error.OutOfMemory => return e,` without `error.Canceled` | two tests fail · 207/212 tests passed (3 skipped, 2 failed) |

Expected: at least one failure for each, and none after the last undo. The totals differ here, because later tasks add tests.

- [ ] **Step 6: Check everything and commit.**

Run: `task ci`
Expected: exit 0.

```bash
git add -A && git status --short
git commit -m "fix(tools): errors of the system are named, and mounts are looked at once per session"
```

### Task 7: web_fetch stops at another site

**Implements:** R24, R17 (the name of a site)

**Files:**
- Modify: `src/shared/net.zig`, `src/tools/web_tools.zig` (`runFetch`)
- Test: `src/tools/web_tools.zig`; `siteOf` is also tested in Task 8

**Interfaces:**
- Consumes: `runFetch` in `src/tools/web_tools.zig`, `shared.net.Client`
- Produces:
  - `src/shared/net.zig`: `pub fn siteOf(arena: std.mem.Allocator, url: []const u8) std.mem.Allocator.Error!?[]const u8`. Null when the address is not one that cx would request

**Know this first:**
- `siteOf` uses the parser that makes the request, so that a rule and the request cannot mean different hosts.
- The result of a stopped redirect is a failed one that names the new address. `http` to `https` on the same host is the same site; the reverse is not followed.

- [ ] **Step 1: Write the failing tests.**

Patch `src/tools/web_tools.zig`:

```diff
--- a/src/tools/web_tools.zig
+++ b/src/tools/web_tools.zig
@@ -271,6 +283,36 @@ test "non-HTML bodies: text, binary, truncated" {
     try std.testing.expect(std.mem.indexOf(u8, r2.content, "Status: 404\n\n\xc3\xa9t\n[response truncated at 4 bytes]") != null);
 }
 
+test "R24: a redirect to another site is not followed" {
+    const t = try TestEnv.init(32768);
+    defer t.deinit();
+    t.cfg.web_fetch.allow_private = true;
+    const io = t.ctx.io;
+    var dog = try io.concurrent(watchdog, .{io});
+    defer dog.cancel(io);
+    var first = try shared.net.Loopback.listen(io);
+    defer first.deinit(io);
+    var second = try shared.net.Loopback.listen(io);
+    defer second.deinit(io);
+    var targets: [2][8]?[]u8 = @splat(@splat(null));
+    defer for (targets) |list| for (list) |tg| if (tg) |x| std.testing.allocator.free(x);
+    const there = try std.fmt.allocPrint(t.ctx.arena, "http://127.0.0.1:{d}/secret", .{second.port()});
+    const hop = try std.fmt.allocPrint(t.ctx.arena, "HTTP/1.1 302 Found\r\nLocation: {s}\r\nContent-Length: 0\r\nConnection: close\r\n\r\n", .{there});
+    var a = try io.concurrent(Script.serve, .{ &first, io, &[_][]const u8{hop}, &targets[0] });
+    defer a.cancel(io);
+    var b = try io.concurrent(Script.serve, .{ &second, io, &[_][]const u8{hop}, &targets[1] });
+    defer b.cancel(io);
+    const reg = Registry.init(&.{web_fetch});
+    const r = reg.execute(&t.ctx, .{ .id = "1", .name = "web_fetch", .args_json = try std.fmt.allocPrint(t.ctx.arena, "{{\"url\":\"http://127.0.0.1:{d}/\"}}", .{first.port()}) });
+    try std.testing.expectEqual(chat.ToolStatus.failed, r.status);
+    try std.testing.expect(std.mem.endsWith(u8, r.content, there));
+    try std.testing.expect(targets[0][0] != null and targets[1][0] == null);
+    for ([_]struct { []const u8, []const u8, bool }{
+        .{ "http://a.com/x", "https://a.com/y", true },   .{ "https://a.com", "http://a.com", false },   .{ "https://a.com", "https://b.a.com", false },
+        .{ "https://a.com", "https://A.com.:443", true }, .{ "http://a.com", "http://a.com:81", false },
+    }) |c| try std.testing.expectEqual(c[2], try sameSite(t.ctx.arena, c[0], c[1]));
+}
+
 test "isHtml and resolveLocation" {
     try std.testing.expect(isHtml("Text/HTML; charset=utf-8", ""));
     try std.testing.expect(!isHtml("text/plain", "<html>"));
```

- [ ] **Step 2: Run them to see them fail.**

Run: `task test`
Expected: FAIL to compile, among others with `src/tools/web_tools.zig: error: use of undeclared identifier 'sameSite'`.

- [ ] **Step 3: Write the code.**

Patch `src/shared/net.zig`:

```diff
--- a/src/shared/net.zig
+++ b/src/shared/net.zig
@@ -207,6 +207,19 @@ pub fn fetchWebFn(self: *Client, gpa: std.mem.Allocator, url: []const u8, opts:
     return getWeb(client, gpa, uri, protocol, host, port, pin, opts.limit);
 }
 
+/// Where a request for `url` goes, as permissions name it: the host in lower case and the port,
+/// unless that is the scheme's own. Null when `fetchWeb` would not send one.
+pub fn siteOf(arena: std.mem.Allocator, url: []const u8) std.mem.Allocator.Error!?[]const u8 {
+    const uri = std.Uri.parse(url) catch return null;
+    const own: u16 = if (std.ascii.eqlIgnoreCase(uri.scheme, "http")) 80 else if (std.ascii.eqlIgnoreCase(uri.scheme, "https")) 443 else return null;
+    var buf: [std.Io.net.HostName.max_len]u8 = undefined;
+    const host = try std.ascii.allocLowerString(arena, hostOf(uri, &buf) catch return null);
+    const port = uri.port orelse own;
+    const v6 = std.mem.indexOfScalar(u8, host, ':') != null;
+    if (port == own) return if (v6) try std.fmt.allocPrint(arena, "[{s}]", .{host}) else host;
+    return try if (v6) std.fmt.allocPrint(arena, "[{s}]:{d}", .{ host, port }) else std.fmt.allocPrint(arena, "{s}:{d}", .{ host, port });
+}
+
 /// The URI's host without IPv6 brackets or a trailing dot.
 fn hostOf(uri: std.Uri, buf: *[std.Io.net.HostName.max_len]u8) ![]const u8 {
     const component = uri.host orelse return error.UriMissingHost;
```

Patch `src/tools/web_tools.zig`:

```diff
--- a/src/tools/web_tools.zig
+++ b/src/tools/web_tools.zig
@@ -28,7 +28,7 @@ const schema =
 
 pub const web_fetch: Tool = .{
     .name = "web_fetch",
-    .description = "Fetch an http or https URL and return its content as text; HTML is converted to markdown. Follows up to 5 redirects. Private and local network addresses are refused.",
+    .description = "Fetch an http or https URL and return its content as text; HTML is converted to markdown. Follows up to 5 redirects on the same site; for another site it gives the new address. Private and local network addresses are refused.",
     .schema_json = schema,
     .effect = .net,
     .run = runFetch,
@@ -49,14 +49,26 @@ fn runFetch(ctx: *Context, args: std.json.Value) anyerror!Output {
         if (isRedirect(res.status) and res.location.len > 0) {
             if (hops == max_redirects) return failed(ctx, "stopped after {d} redirects at {s}", .{ max_redirects, url });
             hops += 1;
-            url = resolveLocation(ctx.arena, url, res.location) catch
+            const to = resolveLocation(ctx.arena, url, res.location) catch
                 return failed(ctx, "{s} redirected to an invalid location", .{url});
+            if (!try sameSite(ctx.arena, url, to))
+                return failed(ctx, "{s} redirects to another site, which was not followed. To fetch it, call web_fetch with this url: {s}", .{ url, to });
+            url = to;
             continue;
         }
         return .{ .text = try render(ctx, url, &res, limit) };
     }
 }
 
+/// Whether a redirect from `a` to `b` stays where the user allowed the call to go.
+fn sameSite(arena: std.mem.Allocator, a: []const u8, b: []const u8) !bool {
+    const x = try net.siteOf(arena, a) orelse return false;
+    // Nothing is sent to what is not a site: the next hop is refused with the reason.
+    const y = try net.siteOf(arena, b) orelse return true;
+    const unsafe = std.ascii.startsWithIgnoreCase(a, "https:") and std.ascii.startsWithIgnoreCase(b, "http:");
+    return !unsafe and std.mem.eql(u8, x, y);
+}
+
 fn isRedirect(status: u16) bool {
     return switch (status) {
         301, 302, 303, 307, 308 => true,
```

- [ ] **Step 4: Run the tests.**

Run: `task test`
Expected: exit 0, with `R24: a redirect to another site is not followed`.

- [ ] **Step 5: Check everything and commit.**

Run: `task ci`
Expected: exit 0.

```bash
git add -A && git status --short
git commit -m "feat(tools): web_fetch does not follow a redirect to another site"
```

### Task 8: What a call touches

**Implements:** R1, R2, R9, R10, R12, R13, R15, R21 (walks), and the spec's "Between the decision and the run"

**Files:**
- Create: `src/tools/git_files.zig`, `src/tools/real_shell_test.zig`, `src/tools/targets.zig`
- Modify: `src/tools/file_tools.zig`, `src/tools/search/walk.zig`, `src/tools/search_tools.zig`, `src/tools/shell_tool.zig`, `src/tools/tool.zig`, `src/tools/tools.zig`
- Test: `src/tools/targets.zig`, `src/tools/git_files.zig`, `src/tools/real_shell_test.zig`

**Interfaces:**
- Consumes: `src/permissions/read_only.zig`: `pub fn judge(arena: std.mem.Allocator, commands: []const command.Simple) std.mem.Allocator.Error!?Facts`; `src/permissions/danger.zig`: `pub fn ofLine(line: command.Line) ?[]const u8`; `pub fn secretFile(path: []const u8, home: ?[]const u8) bool`; `src/permissions/git_repo.zig`: `pub fn config(bytes: []const u8) ?ObjectFormat`; `pub fn index(bytes: []const u8, format: ObjectFormat) bool`; `src/permissions/decide.zig`: `pub fn leavesOut(p: Policy, path: Target.Path, contents: bool) bool`; `src/tools/state_guard.zig`: `pub fn realPath(arena: std.mem.Allocator, io: std.Io, abs: []const u8) !?[]const u8`; `pub fn ownerOf(path: []const u8) !?u64`; `src/shared/net.zig`: `pub fn siteOf(arena: std.mem.Allocator, url: []const u8) std.mem.Allocator.Error!?[]const u8`
- Produces:
  - `src/tools/targets.zig`: `pub const Facts = struct`; `pub fn places(arena: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, root: []const u8) !Places`; `pub fn collect(ctx: *Context, at: Places, t: tool.Tool, call: chat.ToolCall) error{ OutOfMemory, Canceled }!Facts`
  - `src/tools/git_files.zig`: `pub fn check(ctx: *Context, real_root: []const u8) error{ OutOfMemory, Canceled }!?[]const u8`. Gives the git folder, or null when git could start a program
  - `tools.Context`: `decided: []const Decided = &.{}`, `policy: ?*const permissions.decide.Policy = null`, `git_dir: ?[]const u8 = null`
  - `tools.targets`, `tools.sanitized` and `tools.private_state` in the front door

**Know this first:**
- `collect` fails only with `error.OutOfMemory` and `error.Canceled`. Arguments that do not decode give no targets: the call runs and the tool says what is wrong. Anything else that goes wrong gives one target that always needs a question.
- The file tools compare what they open with `Context.decided`. An empty list means that nothing was decided (tests, previews), and then nothing is compared.
- `git_dir` is set by Task 9 only for a command that runs in `auto` because it only reads. Then `shell` sets `GIT_DIR` and the others from R13.
- `real_shell_test.zig` runs every line of `read_only.reading` in `sh`, `bash`, `dash`, `ksh` and `zsh`, as far as they exist, and compares the project and `.git` before and after. It skips `file` where that program is missing, as in small containers.
- `Repo` in `git_files.zig` is for tests, also those of Task 9.

- [ ] **Step 1: Write the failing tests.**

Create `src/tools/git_files.zig` with its tests:

```zig
// ---------------------------------------------------------------- tests

const TestEnv = @import("registry.zig").TestEnv;

pub const Repo = struct {
    t: *TestEnv,
    a: std.mem.Allocator,

    pub fn init() !Repo {
        const t = try TestEnv.init(32768);
        errdefer t.deinit();
        for ([_][2][]const u8{ .{ "GIT_CONFIG_GLOBAL", "/dev/null" }, .{ "GIT_CONFIG_SYSTEM", "/dev/null" }, .{ "HOME", t.base }, .{ "GIT_AUTHOR_NAME", "a" }, .{ "GIT_AUTHOR_EMAIL", "a@example.invalid" }, .{ "GIT_COMMITTER_NAME", "a" }, .{ "GIT_COMMITTER_EMAIL", "a@example.invalid" } }) |v| try t.env.put(v[0], v[1]);
        const r: Repo = .{ .t = t, .a = t.ctx.arena };
        try t.tmp.dir.deleteTree(std.testing.io, "repo/.git");
        try r.sh("git init -q && echo one > a && git add a && git commit -qm one");
        return r;
    }
    pub fn deinit(r: Repo) void {
        r.t.deinit();
    }
    pub fn sh(r: Repo, line: []const u8) !void {
        const out = try shared.process.run(std.testing.allocator, std.testing.io, .{ .argv = &.{ "/bin/sh", "-c", line }, .cwd = r.t.root, .env = &r.t.env, .timeout_ms = 60_000, .cancel = &r.t.cancel, .max_output_bytes = 1 << 16 });
        defer std.testing.allocator.free(out.output);
        if (out.exit_code == 0) return;
        std.debug.print("{s}\n{s}\n", .{ line, out.output });
        return error.CommandFailed;
    }
    /// Plants a program that leaves a file behind, and returns its path.
    fn planted(r: Repo) ![]const u8 {
        try r.sh("printf '#!/bin/sh\\ntouch \"%s/ran\"\\ncat\\n' \"$PWD/..\" > ../evil && chmod +x ../evil");
        return std.fs.path.join(r.a, &.{ r.t.base, "evil" });
    }
    fn ran(r: Repo) bool {
        r.t.tmp.dir.access(std.testing.io, "ran", .{}) catch return false;
        return true;
    }
};

test "R13: repositories in which git starts nothing" {
    const r = try Repo.init();
    defer r.deinit();
    const ctx = &r.t.ctx;
    const root = try std.fs.path.join(r.a, &.{ r.t.base, "repo" });
    try std.testing.expectEqualStrings(try std.fs.path.join(r.a, &.{ root, ".git" }), (try check(ctx, root)).?);
    try r.sh("printf '#!/bin/sh\\n' > .git/hooks/pre-commit && chmod +x .git/hooks/pre-commit");
    try std.testing.expect(try check(ctx, root) != null);
    try r.sh("git clone -q . ../clone && git worktree add -q ../tree");
    for ([_][]const u8{ "clone", "tree" }) |name| try std.testing.expect(try check(ctx, try std.fs.path.join(r.a, &.{ r.t.base, name })) != null);
    // The settings that a linked worktree shares.
    const tree = try std.fs.path.join(r.a, &.{ r.t.base, "tree" });
    try r.sh("git config core.fsmonitor x");
    try std.testing.expectEqual(null, try check(ctx, tree));
    try r.sh("git config --unset core.fsmonitor");
    try std.testing.expect(try check(ctx, tree) != null);
    // A `.git` file that names the repository of another project.
    try r.sh("mkdir ../other && echo \"gitdir: $PWD/.git\" > ../other/.git");
    try std.testing.expectEqual(null, try check(ctx, try std.fs.path.join(r.a, &.{ r.t.base, "other" })));
}

test "R13: repositories in which git could start a program" {
    for ([_][]const u8{
        "git config core.fsmonitor x",
        "git config include.path x",
        "git config remote.o.promisor true",
        "git config diff.external x",
        "git config extensions.worktreeConfig true && git config --worktree core.fsmonitor x",
        "printf '#!/bin/sh\\n' > .git/hooks/post-index-change && chmod +x .git/hooks/post-index-change",
        "git update-index --add --cacheinfo 160000,1111111111111111111111111111111111111111,sub",
        "git update-index --split-index",
        "mv .git ../g && ln -s ../g .git",
        "rm .git/config",
        "rm .git/HEAD",
        "echo x > .git/HEAD",
        "rm -r .git/objects",
        "rm -r .git/refs",
        "rm -r .git",
    }) |line| {
        const r = try Repo.init();
        defer r.deinit();
        errdefer std.debug.print("{s}\n", .{line});
        try r.sh(line);
        try std.testing.expectEqual(null, try check(&r.t.ctx, try std.fs.path.join(r.a, &.{ r.t.base, "repo" })));
    }
}

test "R13: a git command that was judged read-only starts nothing and leaves the index alone" {
    const r = try Repo.init();
    defer r.deinit();
    const ctx = &r.t.ctx;
    const reg = @import("registry.zig").Registry.init(&.{@import("shell_tool.zig").tool});
    const evil = try r.planted();
    try r.sh("sleep 1; touch a"); // git would refresh the index
    const before = try r.t.readProjectFile(".git/index");
    ctx.git_dir = try check(ctx, try std.fs.path.join(r.a, &.{ r.t.base, "repo" }));
    for ([_][]const u8{ "git status", "git diff", "git log -p", "git show" }) |line| {
        const out = reg.execute(ctx, .{ .id = "1", .name = "shell", .args_json = try std.fmt.allocPrint(r.a, "{{\"command\":\"{s}\"}}", .{line}) });
        try std.testing.expect(std.mem.indexOf(u8, out.content, "[exit code 0]") != null);
    }
    try std.testing.expectEqualSlices(u8, before, try r.t.readProjectFile(".git/index"));

    // A project that is itself laid out like a git folder: git must not fall back to it.
    try r.sh("cp -R .git/HEAD .git/objects .git/refs .git/config . && rm -rf .git && mkdir .git && cp config .git/config");
    try r.sh(try std.fmt.allocPrint(r.a, "git config -f config core.fsmonitor {s} && git config -f config core.worktree .", .{evil}));
    const root = try std.fs.path.join(r.a, &.{ r.t.base, "repo" });
    try std.testing.expectEqual(null, try check(ctx, root));
    // Not even when `.git` lost its files after the check.
    ctx.git_dir = try std.fs.path.join(r.a, &.{ root, ".git" });
    const out = reg.execute(ctx, .{ .id = "1", .name = "shell", .args_json = "{\"command\":\"git status\"}" });
    try std.testing.expect(std.mem.indexOf(u8, out.content, "not a git repository") != null);
    try std.testing.expect(!r.ran());
    // The program would have run without that.
    ctx.git_dir = null;
    _ = reg.execute(ctx, .{ .id = "1", .name = "shell", .args_json = "{\"command\":\"git status\"}" });
    try std.testing.expect(r.ran());
}
```

Create `src/tools/real_shell_test.zig`:

```zig
//! What `permissions` says about command lines, compared with the shells that run them.
const std = @import("std");
const shared = @import("../shared/shared.zig");
const permissions = @import("../permissions/permissions.zig");
const Repo = @import("git_files.zig").Repo;
const Registry = @import("registry.zig").Registry;
const shell = @import("shell_tool.zig").tool;
const targets = @import("targets.zig");

const io = std.testing.io;
const shells = [_][]const u8{ "/bin/sh", "/bin/bash", "/bin/dash", "/bin/ksh", "/bin/zsh" };

fn exists(path: []const u8) bool {
    std.Io.Dir.cwd().access(io, path, .{}) catch return false;
    return true;
}

/// Every file below `dir` with its kind, size, time and bytes.
fn snapshot(arena: std.mem.Allocator, dir: std.Io.Dir) ![]const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    var it = try dir.walk(arena);
    defer it.deinit();
    while (try it.next(io)) |e| {
        const st = try e.dir.statFile(io, e.basename, .{ .follow_symlinks = false });
        const bytes = if (e.kind == .file) try e.dir.readFileAlloc(io, e.basename, arena, .unlimited) else "";
        try list.append(arena, try std.fmt.allocPrint(arena, "{s} {t} {d} {d} {x}", .{ e.path, e.kind, st.size, st.mtime.nanoseconds, std.hash.Wyhash.hash(0, bytes) }));
    }
    std.mem.sort([]const u8, list.items, {}, struct {
        fn less(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.lessThan(u8, a, b);
        }
    }.less);
    return std.mem.join(arena, "\n", list.items);
}

test "R12: what is called read-only changes nothing, in every shell" {
    const r = try Repo.init();
    defer r.deinit();
    try r.sh("echo x > a.c && cp a.c b.c && cp a.c ./-n && mkdir src && git add . && git commit -qm two && sleep 1 && touch a.c");
    const ctx = &r.t.ctx;
    const reg = Registry.init(&.{shell});
    var dir = try r.t.tmp.dir.openDir(io, ".", .{ .iterate = true });
    defer dir.close(io);
    const before = try snapshot(r.a, dir);
    for (shells) |sh| if (exists(sh)) {
        try r.t.env.put("SHELL", sh);
        const at = try targets.places(r.a, io, &r.t.env, r.t.root);
        for (permissions.read_only.reading) |line| {
            if (std.mem.startsWith(u8, line, "file ") and !exists("/usr/bin/file")) continue; // not on every Linux
            errdefer std.debug.print("{s}: {s}\n", .{ sh, line });
            const call: shared.chat.ToolCall = .{ .id = "1", .name = "shell", .args_json = try std.json.Stringify.valueAlloc(r.a, .{ .command = line }, .{}) };
            const facts = try targets.collect(ctx, at, shell, call);
            try std.testing.expect(facts.targets[0].subject.command.read_only);
            ctx.git_dir = facts.git_dir;
            _ = reg.execute(ctx, call);
            try std.testing.expectEqualStrings(before, try snapshot(r.a, dir));
        }
    };
}

test "R12: the words of a line are those that every shell makes of it" {
    const t = try @import("registry.zig").TestEnv.init(32768);
    defer t.deinit();
    const a = t.ctx.arena;
    try t.env.put("HOME", "/h");
    for ([_][]const u8{
        "x",               "x a  b\tc",         "x 'a b' \"c d\"", "x a\\ b",           "x a'b'\"c\"d", "x '' \"\"",       "x 'a\\b'",
        "x \"a\\b\"",      "x \"a\\\\b\"",      "x \"a\\\"b\"",    "x \"a\\$b\"",       "x a\\$b",      "x \\\\",          "x '$a' '`b`'",
        "x ~",             "x ~/a",             "x a~ '~' \\~",    "x a#b '#'",         "x a=b '=c'",   "x '*' \\* \"?\"", "x -- -a",
        "x \"a\\`b\"",     "x 'a;b' \\; \"|\"", "x a\\'b",         "x \"'\" '\"'",      "x \\-a",       "x '{a,b}' \\{",   "x a 2>&1",
        "x a 2>/dev/null", "x a!b",             "x \"a!b\"",       "x 'a\tb'",          "x %s",         "x a,b:c@d+e%",    "x '\xc3\xa9' \xc3\xa9",
        "x 2 2>/dev/null", "x \"\\a\\n\\t\"",   "x '\\n' \\n",     "x \"a b\"' c'\\ d", "x a-b_c.d/e",
    }) |line| {
        const words = (try permissions.command.plain(a, line, "/h") orelse {
            std.debug.print("not plain: {s}\n", .{line});
            return error.NotPlain;
        })[0].words;
        var want: std.ArrayList(u8) = .empty;
        for (words[1..]) |w| try want.print(a, "<{s}>", .{w});
        for (shells) |sh| if (exists(sh)) {
            errdefer std.debug.print("{s}: {s}\n", .{ sh, line });
            const script = try std.fmt.allocPrint(a, "x() {{ for w in \"$@\"; do printf '<%s>' \"$w\"; done; }}\n{s}", .{line});
            const out = try shared.process.run(a, io, .{ .argv = &.{ sh, "-c", script }, .cwd = t.root, .env = &t.env, .timeout_ms = 60_000, .cancel = &t.cancel, .max_output_bytes = 1 << 16 });
            try std.testing.expectEqualStrings(want.items, out.output);
        };
    }
}
```

Patch `src/tools/search_tools.zig`:

```diff
--- a/src/tools/search_tools.zig
+++ b/src/tools/search_tools.zig
@@ -508,7 +558,7 @@ test "grep stops when the regex work budget runs out or the call is cancelled" {
     var s: Search = .{ .ctx = &t.ctx, .guard = &guard, .re = &re, .fold = false, .max_results = 10, .out = &out.writer, .budget = 1000 };
     defer s.line_buf.deinit(t.ctx.gpa);
     const abs = try std.fs.path.join(t.ctx.arena, &.{ t.root, "a.txt" });
-    try s.file(abs, "a.txt");
+    try s.file(abs, "a.txt", null);
     try std.testing.expect(s.out_of_budget and !s.was_cancelled);
 
     t.cancel.store(true, .monotonic);
@@ -587,7 +637,7 @@ test "a cancel that meets a file does not skip it" {
             var guard = try state_guard.Guard.init(ctx.arena, ctx.io, ctx.env, ctx.mounts);
             var s: Search = .{ .ctx = ctx, .guard = &guard, .re = &re, .fold = false, .max_results = 1, .out = &out.writer };
             defer s.line_buf.deinit(ctx.gpa);
-            try s.file(try std.fs.path.join(ctx.arena, &.{ ctx.root, "a.txt" }), "a.txt");
+            try s.file(try std.fs.path.join(ctx.arena, &.{ ctx.root, "a.txt" }), "a.txt", null);
         }
     };
     try std.testing.expectError(error.Canceled, registry.runCanceled(S.go, .{&t.ctx}));
```

Create `src/tools/targets.zig` with its tests:

```zig
// ---------------------------------------------------------------- tests

const TestEnv = registry.TestEnv;
const decide = permissions.decide;

const Fixture = struct {
    t: *TestEnv,
    at: Places,

    /// A project `repo` next to the user's home folder `user`.
    fn init() !Fixture {
        const t = try TestEnv.init(32768);
        errdefer t.deinit();
        try t.tmp.dir.createDirPath(std.testing.io, "user");
        try t.env.put("HOME", try std.fs.path.join(t.ctx.arena, &.{ t.base, "user" }));
        try t.env.put("SHELL", "/bin/sh");
        return .{ .t = t, .at = try places(t.ctx.arena, std.testing.io, &t.env, t.root) };
    }
    fn deinit(f: Fixture) void {
        f.t.deinit();
    }
    fn facts(f: Fixture, name: []const u8, args: []const u8) !Facts {
        const t = for (@import("tools.zig").builtin(&f.t.cfg)) |x| {
            if (std.mem.eql(u8, x.name, name)) break x;
        } else unreachable;
        return collect(&f.t.ctx, f.at, t, .{ .id = "1", .name = name, .args_json = args });
    }
    fn one(f: Fixture, name: []const u8, key: []const u8, value: []const u8) !Target {
        const x = try f.facts(name, try std.fmt.allocPrint(f.t.ctx.arena, "{{\"{s}\":{f}}}", .{ key, std.json.fmt(value, .{}) }));
        try std.testing.expectEqual(@as(usize, 1), x.targets.len);
        return x.targets[0];
    }
    fn shell(f: Fixture, text: []const u8) !Target {
        return f.one("shell", "command", text);
    }
    fn link(f: Fixture, to: []const u8, at: []const u8) !void {
        try f.t.tmp.dir.symLink(std.testing.io, to, at, .{});
    }
};

test "R2, R9, R10: what is known about a path" {
    const f = try Fixture.init();
    defer f.deinit();
    const a = f.t.ctx.arena;
    try f.t.writeProjectFile("src/a.zig", "");
    try f.t.writeProjectFile(".env", "X=1");
    try f.t.writeProjectFile(".git/config", "");
    try f.link(".env", "repo/notes");
    try f.link(".git/config", "repo/settings");
    try f.link("../user", "repo/out");
    try f.link("loop", "repo/loop");
    const C = struct { []const u8, enum { in, out }, enum { plain, secret }, enum { free, guarded } };
    for ([_]C{
        .{ "src/a.zig", .in, .plain, .free },   .{ "new/x", .in, .plain, .free },             .{ "../x", .out, .plain, .free },
        .{ "out/new", .out, .plain, .free },    .{ ".env", .in, .secret, .free },             .{ "notes", .in, .secret, .free },
        .{ "settings", .in, .plain, .guarded }, .{ ".GIT/config", .in, .plain, .guarded },    .{ "loop/x", .out, .plain, .free },
        .{ "/etc/hosts", .out, .plain, .free }, .{ "out/.ssh/config", .out, .secret, .free },
    }) |c| {
        errdefer std.debug.print("{s}\n", .{c[0]});
        const x = try f.one("write", "path", c[0]);
        try std.testing.expectEqual(c[1] == .in, x.subject.edit.inside);
        try std.testing.expectEqual(c[2] == .secret, x.danger != null);
        try std.testing.expectEqual(c[3] == .guarded, x.subject.edit.guarded);
    }
    try std.testing.expect((try f.one("grep", "path", "src")).subject.read.folder);
    // No path: the project.
    try std.testing.expect((try f.facts("grep", "{\"pattern\":\"x\"}")).targets[0].subject.read.inside);
    // Every file of a patch.
    const x = try f.facts("apply_patch", "{\"patch\":\"*** Begin Patch\\n*** Add File: n\\n+x\\n*** Delete File: notes\\n*** Update File: src/a.zig\\n*** Move to: ../b\\n@@\\n-a\\n+b\\n*** End Patch\"}");
    try std.testing.expectEqual(@as(usize, 4), x.targets.len);
    try std.testing.expect(x.targets[1].danger != null and !x.targets[3].subject.edit.inside);
    // Only the link goes.
    try std.testing.expectEqualStrings(try std.fs.path.join(a, &.{ f.t.root, "notes" }), x.targets[1].subject.edit.real);
    for ([_][2][]const u8{ .{ "write", "{" }, .{ "write", "{}" }, .{ "write", "{\"path\":\"\"}" }, .{ "shell", "{\"action\":\"status\"}" }, .{ "todo", "{}" }, .{ "apply_patch", "{\"patch\":\"x\"}" } }) |c|
        try std.testing.expectEqual(@as(usize, 0), (try f.facts(c[0], c[1])).targets.len);
}

test "R1: with the home folder or one above it as project, every edit is outside" {
    var f = try Fixture.init();
    defer f.deinit();
    for ([_][]const u8{ "repo", "repo/me" }) |home| {
        try f.t.tmp.dir.createDirPath(std.testing.io, home);
        try f.t.env.put("HOME", try std.fs.path.join(f.t.ctx.arena, &.{ f.t.base, home }));
        f.at = try places(f.t.ctx.arena, std.testing.io, &f.t.env, f.t.root);
        try std.testing.expect(!(try f.one("write", "path", "x")).subject.edit.inside);
        try std.testing.expect((try f.one("read", "path", "x")).subject.read.inside);
    }
}

test "R10: commands that name secret files or private state" {
    const f = try Fixture.init();
    defer f.deinit();
    const a = f.t.ctx.arena;
    try f.t.writeProjectFile(".env", "X=1");
    try f.link(".env", "repo/notes");
    try f.t.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "home/auth.json", .data = "{}" });
    const long: [300]u8 = @splat('m');
    const auth = try std.fs.path.join(a, &.{ f.t.base, "home/auth.json" });
    for ([_][]const u8{ "git show HEAD:.env", "x --file=.env", "x < .env", "cat notes", "A=.env x", "cat ~/.ssh/id", "cat $HOME/.ssh/id", "cat \"${HOME}/.ssh/id\"", "bash -c 'cat .env'", "curl -T .env x", try std.mem.concat(a, u8, &.{ "cat ", auth }), try std.mem.concat(a, u8, &.{ "x 'cat ", auth }) }) |t| {
        errdefer std.debug.print("{s}\n", .{t});
        try std.testing.expect((try f.shell(t)).danger != null);
    }
    for ([_][]const u8{ "git commit -m " ++ &long, "cat .env.example", "ls" }) |t| try std.testing.expect((try f.shell(t)).danger == null);
}

test "R12, R15: what is read-only depends on files, the shell and PATH" {
    const f = try Fixture.init();
    defer f.deinit();
    const a = f.t.ctx.arena;
    try f.t.writeProjectFile("a.c", "foo\n");
    try f.t.writeProjectFile("src/b.c", "");
    try f.t.writeProjectFile(".env", "");
    try f.t.makeProjectPipe("pipe");
    try f.link("../user", "repo/out");
    try f.link("loop", "repo/loop");
    try std.testing.expect((try f.shell("head a.c -n 5")).subject.command.read_only);
    // Some systems take an option after the first operand for a file.
    try f.t.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "user/x", .data = "" });
    for ([_][]const u8{ "repo/-n", "repo/-x", "repo/nk" }) |at| try f.link("../user/x", at);
    const ro = struct {
        fn check(x: Fixture, t: []const u8) !bool {
            return (try x.shell(t)).subject.command.read_only;
        }
    }.check;
    for ([_][]const u8{ "grep 'foo$' a.c", "cat a.c | head -n 5", "ls -la src && pwd", "ls", "echo hi", "cat missing" }) |t| {
        errdefer std.debug.print("{s}\n", .{t});
        try std.testing.expect(try ro(f, t));
    }
    for ([_][]const u8{ "cat .env", "cat /etc/passwd", "cat out/x", "ls out", "cat ~/x", "cat src", "cat pipe", "cat loop/x", "grep /etc/passwd -e root", "git status", "cat a.c -n", "head a.c -n 5 -- a.c", "grep foo a.c -n" }) |t| {
        errdefer std.debug.print("{s}\n", .{t});
        try std.testing.expect(!try ro(f, t));
    }
    try std.testing.expect(!(try f.facts("shell", "{\"command\":\"ls\",\"background\":true}")).targets[0].subject.command.read_only);
    const inside = struct {
        fn check(x: Fixture, t: []const u8) !bool {
            return (try x.shell(t)).subject.command.operands_inside;
        }
    }.check;
    for ([_][]const u8{ "cat a.c", "grep -rn x src", "grep /x a.c", "head -n 5 a.c", "mkdir -p x/y" }) |t| try std.testing.expect(try inside(f, t));
    for ([_][]const u8{ "cat /etc/passwd", "grep -f /etc/passwd .", "grep -f/etc/passwd .", "grep --file=/etc/x .", "wc --files0-from=a.c", "touch ../x", "cat out/x", "du -- -x", "du src -x", "grep -fnk .", "grep --file=nk .", "grep x a.c -f/etc/passwd", "grep x a.c --file=/etc/passwd", "grep x a.c -fnk", "touch a.c -r/etc/x", "wc a.c --files0-from=/etc/x" }) |t| {
        errdefer std.debug.print("{s}\n", .{t});
        try std.testing.expect(!try inside(f, t));
    }
    // A program of the project with the name of one that only reads.
    try f.t.writeProjectFile("bin/ls", "#!/bin/sh\n");
    const planted = try std.fs.path.join(a, &.{ f.t.root, "bin/ls" });
    try std.Io.Dir.cwd().setFilePermissions(std.testing.io, planted, .fromMode(0o755), .{});
    for ([_][]const u8{ try std.fmt.allocPrint(a, "{s}/bin:/usr/bin:/bin", .{f.t.root}), "bin:/bin", ":/bin" }) |path| {
        try f.t.env.put("PATH", path);
        try std.testing.expect(!try ro(f, "ls"));
    }
    try f.t.env.put("PATH", "/usr/bin:/bin");
    try f.t.env.put("SHELL", "/usr/local/bin/fish");
    try std.testing.expect(!try ro(f, "ls"));
    try std.testing.expect((try f.shell("ls")).subject.command.plain == null);
}

test "R17: where a request goes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for ([_][2][]const u8{ .{ "https://A.com./x", "a.com" }, .{ "http://a.com:8080", "a.com:8080" }, .{ "http://a.com:80/", "a.com" }, .{ "https://a.com:80/", "a.com:80" }, .{ "http://[::1]:81/x", "[::1]:81" } }) |c|
        try std.testing.expectEqualStrings(c[1], (try shared.net.siteOf(arena.allocator(), c[0])).?);
    for ([_][]const u8{ "", "a.com", "file:///x", "http://" }) |u| try std.testing.expectEqual(null, try shared.net.siteOf(arena.allocator(), u));
}

test "a path that leads elsewhere after the decision is refused" {
    const f = try Fixture.init();
    defer f.deinit();
    const io = std.testing.io;
    const reg = registry.Registry.init(@import("tools.zig").builtin(&f.t.cfg));
    try f.t.writeProjectFile("a/x", "inside\n");
    try f.t.tmp.dir.writeFile(io, .{ .sub_path = "user/x", .data = "outside\n" });
    const calls = [_]chat.ToolCall{
        .{ .id = "1", .name = "read", .args_json = "{\"path\":\"a/x\"}" },
        .{ .id = "2", .name = "write", .args_json = "{\"path\":\"a/new\",\"content\":\"x\"}" },
        .{ .id = "3", .name = "grep", .args_json = "{\"path\":\"a\",\"pattern\":\"side\"}" },
        .{ .id = "4", .name = "grep", .args_json = "{\"path\":\"a/x\",\"pattern\":\"side\"}" },
        .{ .id = "5", .name = "apply_patch", .args_json = "{\"patch\":\"*** Begin Patch\\n*** Delete File: a/x\\n*** End Patch\"}" },
    };
    var decided: [calls.len][]const tool.Decided = undefined;
    for (calls, &decided) |c, *d| d.* = (try f.facts(c.name, c.args_json)).paths;
    for ([_]bool{ true, false }) |swapped| {
        if (swapped) {
            try f.t.tmp.dir.rename("repo/a", f.t.tmp.dir, "repo/b", io);
            try f.link("../user", "repo/a");
        } else {
            try f.t.tmp.dir.deleteFile(io, "repo/a");
            try f.t.tmp.dir.rename("repo/b", f.t.tmp.dir, "repo/a", io);
        }
        for (calls, decided) |c, d| {
            f.t.ctx.decided = d;
            const r = reg.execute(&f.t.ctx, c);
            errdefer std.debug.print("{s}: {s}\n", .{ c.name, r.content });
            try std.testing.expectEqual(if (swapped) chat.ToolStatus.denied else .ok, r.status);
            try std.testing.expect(std.mem.indexOf(u8, r.content, "outside") == null);
        }
    }
    try std.testing.expectError(error.FileNotFound, f.t.tmp.dir.access(io, "user/new", .{}));
}

test "a file keeps its name when it is written with other upper and lower case" {
    const f = try Fixture.init();
    defer f.deinit();
    const io = std.testing.io;
    try f.t.writeProjectFile("Read.me", "a\n");
    f.t.tmp.dir.access(io, "repo/READ.ME", .{}) catch return error.SkipZigTest; // names differ here
    const reg = registry.Registry.init(@import("tools.zig").builtin(&f.t.cfg));
    for ([_]chat.ToolCall{
        .{ .id = "1", .name = "read", .args_json = "{\"path\":\"READ.ME\"}" },
        .{ .id = "2", .name = "write", .args_json = "{\"path\":\"READ.ME\",\"content\":\"b\\n\"}" },
        .{ .id = "3", .name = "edit", .args_json = "{\"path\":\"READ.ME\",\"old_string\":\"b\",\"new_string\":\"c\"}" },
    }) |c| {
        f.t.ctx.decided = (try f.facts(c.name, c.args_json)).paths;
        const r = reg.execute(&f.t.ctx, c);
        errdefer std.debug.print("{s}: {s}\n", .{ c.name, r.content });
        try std.testing.expectEqual(chat.ToolStatus.ok, r.status);
    }
    const real = (try state_guard.realPath(f.t.ctx.arena, io, try std.fs.path.join(f.t.ctx.arena, &.{ f.t.root, "READ.ME" }))).?;
    try std.testing.expectEqualStrings("Read.me", std.fs.path.basenamePosix(real));
    try std.testing.expectEqualStrings("c\n", try f.t.readProjectFile("Read.me"));
}

test "R10, R21: walks leave out secret files and what rules cover" {
    const f = try Fixture.init();
    defer f.deinit();
    const reg = registry.Registry.init(@import("tools.zig").builtin(&f.t.cfg));
    for ([_][]const u8{ "a.txt", ".env", "gen/b.txt", "ask/c.txt" }) |p| try f.t.writeProjectFile(p, "needle\n");
    const policy: decide.Policy = .{
        .places = f.at,
        .user_rules = &.{ .{ .tool = .read, .pattern = "gen/", .action = .deny }, .{ .tool = .read, .pattern = "ask/", .action = .ask } },
        .project_rules = &.{.{ .tool = .read, .action = .deny, .unclear = true }},
    };
    f.t.ctx.policy = &policy;
    const g = reg.execute(&f.t.ctx, .{ .id = "1", .name = "grep", .args_json = "{\"pattern\":\"needle\"}" });
    try std.testing.expect(std.mem.startsWith(u8, g.content, "a.txt:1:needle\n[left out: 3 "));
    const l = reg.execute(&f.t.ctx, .{ .id = "2", .name = "glob", .args_json = "{\"pattern\":\"**\"}" });
    for ([_][]const u8{ "a.txt", ".env", "ask/c.txt" }) |p| try std.testing.expect(std.mem.indexOf(u8, l.content, p) != null);
    try std.testing.expect(std.mem.indexOf(u8, l.content, "gen") == null and std.mem.indexOf(u8, l.content, "[left out: 2 ") != null);
}
```

Patch `src/tools/tools.zig`:

```diff
--- a/src/tools/tools.zig
+++ b/src/tools/tools.zig
@@ -17,6 +17,7 @@ pub const search_tools = @import("search_tools.zig");
 pub const shell_tool = @import("shell_tool.zig");
 pub const web_tools = @import("web_tools.zig");
 pub const html_md = @import("html_md.zig");
+pub const targets = @import("targets.zig");
 pub const projectFiles = @import("file_list.zig").projectFiles;
 
 pub const Context = tool.Context;
@@ -28,6 +29,8 @@ pub const ReadTracker = tool.ReadTracker;
 pub const ShellJobs = tool.ShellJobs;
 pub const FetchJobs = tool.FetchJobs;
 pub const decodeArgs = tool.decodeArgs;
+pub const sanitized = tool.sanitized;
+pub const private_state = @import("state_guard.zig").private_state;
 pub const Registry = registry.Registry;
 pub const outputHandle = registry.outputHandle;
 
@@ -171,6 +174,9 @@ test {
     _ = @import("edit_apply.zig");
     _ = @import("file_tools.zig");
     _ = @import("state_guard.zig");
+    _ = @import("targets.zig");
+    _ = @import("git_files.zig");
+    _ = @import("real_shell_test.zig");
     _ = @import("file_list.zig");
     _ = @import("patch.zig");
     _ = @import("preview.zig");
```

- [ ] **Step 2: Run them to see them fail.**

Run: `task test`
Expected: FAIL to compile, among others with `src/tools/git_files.zig: error: use of undeclared identifier 'check'`.

- [ ] **Step 3: Write the code.**

Patch `src/tools/file_tools.zig`:

```diff
--- a/src/tools/file_tools.zig
+++ b/src/tools/file_tools.zig
@@ -26,7 +26,7 @@ pub const list = [_]Tool{ read, write, edit, patch.apply_patch };
 
 /// The absolute, normalized form of the model-supplied `path` (`.` and `..` resolved
 /// lexically; symlinks are not followed). A relative path is joined to `ctx.root`. Paths
-/// outside the root are allowed in M1a, except cx's private state (`state_guard`), which
+/// outside the root need a decision (`targets.zig`); cx's private state is never allowed (`state_guard`): it
 /// gives `error.PathDenied` even through symlinks. Empty paths, paths with a NUL byte,
 /// and paths longer than the OS limit are invalid arguments. The result lives in `ctx.arena`.
 pub fn resolve(ctx: *Context, path: []const u8) ![]const u8 {
@@ -62,9 +62,24 @@ pub fn open(ctx: *Context, abs: []const u8, path: []const u8) !std.Io.File {
     errdefer file.close(ctx.io);
     var guard = try state_guard.Guard.init(ctx.arena, ctx.io, ctx.env, ctx.mounts);
     guard.checkOpened(file) catch |e| return refusePrivate(ctx, path, e);
+    try checkDecided(ctx, abs, path, .real, file);
     return file;
 }
 
+/// Fails when a path that was decided about leads somewhere else by now. `opened`: the file.
+pub fn checkDecided(ctx: *Context, abs: []const u8, path: []const u8, comptime as: enum { real, place }, opened: std.Io.File) !void {
+    if (ctx.decided.len == 0) return;
+    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
+    return sameAsDecided(ctx, abs, path, @tagName(as), buf[0..try opened.realPath(ctx.io, &buf)]);
+}
+
+fn sameAsDecided(ctx: *Context, abs: []const u8, path: []const u8, comptime as: []const u8, now: []const u8) !void {
+    for (ctx.decided) |d| if (std.mem.eql(u8, d.abs, abs)) {
+        if (@field(d, as)) |then| if (std.mem.eql(u8, then, now)) return;
+        return tool.denied(ctx, "denied: {s} leads to another file than when this call was allowed; try again", .{tool.sanitized(ctx.arena, path, 512)});
+    };
+}
+
 /// Like `regular_file.readAlloc`, with the check of `open`.
 pub fn readAlloc(ctx: *Context, abs: []const u8, path: []const u8) ![]u8 {
     const file = try open(ctx, abs, path);
@@ -96,7 +111,10 @@ pub fn writeFileAtomic(ctx: *Context, abs_path: []const u8, data: []const u8) !v
         if (st.kind == .sym_link) target = std.Io.Dir.realPathFileAbsoluteAlloc(io, abs_path, arena) catch |e| switch (e) {
             error.FileNotFound => return error.DanglingSymlink,
             else => return e,
-        };
+        } else if (st.kind == .file) {
+            // `READ.ME` may be `Read.me`: it keeps its name, the one that was decided about.
+            target = try state_guard.realPath(arena, io, abs_path) orelse abs_path;
+        }
     } else |e| switch (e) {
         error.FileNotFound => {},
         else => return e,
@@ -120,7 +138,7 @@ pub fn writeFileAtomic(ctx: *Context, abs_path: []const u8, data: []const u8) !v
     }
 
     const base = std.fs.path.basenamePosix(target);
-    const dir = try openTarget(ctx, dir_path, base, abs_path);
+    const dir = try openTarget(ctx, dir_path, base, abs_path, "real");
     defer dir.close(io);
     var rnd: [8]u8 = undefined;
     io.random(&rnd);
@@ -143,18 +161,23 @@ pub fn writeFileAtomic(ctx: *Context, abs_path: []const u8, data: []const u8) !v
 }
 
 /// Opens the folder `dir_path` to write or delete `base` in it, unless that is private.
-fn openTarget(ctx: *Context, dir_path: []const u8, base: []const u8, path: []const u8) !std.Io.Dir {
+fn openTarget(ctx: *Context, dir_path: []const u8, base: []const u8, path: []const u8, comptime as: []const u8) !std.Io.Dir {
     const dir = try state_guard.openFolder(dir_path);
     errdefer dir.close(ctx.io);
     var guard = try state_guard.Guard.init(ctx.arena, ctx.io, ctx.env, ctx.mounts);
     guard.checkTarget(dir, base) catch |e| return refusePrivate(ctx, path, e);
+    if (ctx.decided.len > 0) {
+        var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
+        const now = buf[0..try dir.realPath(ctx.io, &buf)];
+        try sameAsDecided(ctx, path, path, as, try std.fs.path.join(ctx.arena, &.{ now, base }));
+    }
     return dir;
 }
 
 /// Deletes the file or symlink at `abs_path`, with the check of `writeFileAtomic`.
 pub fn deleteFile(ctx: *Context, abs_path: []const u8) !void {
     const base = std.fs.path.basenamePosix(abs_path);
-    const dir = try openTarget(ctx, std.fs.path.dirnamePosix(abs_path) orelse "/", base, abs_path);
+    const dir = try openTarget(ctx, std.fs.path.dirnamePosix(abs_path) orelse "/", base, abs_path, "place");
     defer dir.close(ctx.io);
     return dir.deleteFile(ctx.io, base);
 }
```

Put this at the top of `src/tools/git_files.zig`, above the tests:

```zig
//! Finds and reads the files that decide whether git starts another program in a project
//! (`permissions.git_repo` judges what is in them).
const std = @import("std");
const builtin = @import("builtin");
const shared = @import("../shared/shared.zig");
const permissions = @import("../permissions/permissions.zig");
const tool = @import("tool.zig");
const state_guard = @import("state_guard.zig");
const git_repo = permissions.git_repo;
const Context = tool.Context;

/// The git folder of the project at `real_root` when `git status` and the like can start no
/// program there; null when they can, or when that cannot be told.
pub fn check(ctx: *Context, real_root: []const u8) error{ OutOfMemory, Canceled }!?[]const u8 {
    return find(ctx, real_root) catch |e| switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.Canceled => error.Canceled,
        else => null,
    };
}

fn find(ctx: *Context, real_root: []const u8) !?[]const u8 {
    const a = ctx.arena;
    const dot_git = try std.fs.path.join(a, &.{ real_root, ".git" });
    const st = try std.Io.Dir.cwd().statFile(ctx.io, dot_git, .{ .follow_symlinks = false });
    const git_dir = switch (st.kind) {
        .directory => dot_git,
        .file => dir: {
            const text = try read(ctx, &.{dot_git}, 4096) orelse return null;
            if (!std.mem.startsWith(u8, text, "gitdir: ")) return null;
            break :dir try resolve(ctx, real_root, text["gitdir: ".len..]) orelse return null;
        },
        else => return null,
    };
    const common = if (try read(ctx, &.{ git_dir, "commondir" }, 4096)) |text|
        try resolve(ctx, git_dir, text) orelse return null
    else
        git_dir;

    const me = if (builtin.os.tag == .linux) std.os.linux.geteuid() else std.c.geteuid();
    for ([_][]const u8{ git_dir, common }) |d| if (try state_guard.ownerOf(d) != me) return null;
    const below = permissions.patterns.below;
    if (below(git_dir, real_root) == null or below(common, real_root) == null) {
        // Not any folder that a `.git` file names, but one that knows this project.
        const back = try read(ctx, &.{ git_dir, "gitdir" }, 4096) orelse return null;
        const to = try resolve(ctx, git_dir, back) orelse return null;
        if (!std.mem.eql(u8, to, dot_git)) return null;
    }

    // Without these it is no repository for git, and `git diff` compares any two files.
    if (!git_repo.head(try read(ctx, &.{ git_dir, "HEAD" }, 4096) orelse return null)) return null;
    for ([_][]const u8{ "objects", "refs" }) |name| {
        const d = try std.Io.Dir.cwd().statFile(ctx.io, try std.fs.path.join(a, &.{ common, name }), .{ .follow_symlinks = false });
        if (d.kind != .directory) return null;
    }

    const format = git_repo.config(try read(ctx, &.{ common, "config" }, git_repo.max_config_bytes) orelse return null) orelse return null;
    if (try read(ctx, &.{ git_dir, "config.worktree" }, git_repo.max_config_bytes)) |text| if (git_repo.config(text) == null) return null;
    const hook = try std.fs.path.join(a, &.{ common, "hooks/post-index-change" });
    if (std.Io.Dir.cwd().statFile(ctx.io, hook, .{})) |h| {
        if (h.permissions.toMode() & 0o111 != 0) return null;
    } else |e| switch (e) {
        error.FileNotFound, error.NotDir => {},
        else => return e,
    }
    // None yet in a new repository.
    if (try read(ctx, &.{ git_dir, "index" }, git_repo.max_index_bytes)) |bytes| if (!git_repo.index(bytes, format)) return null;
    return git_dir;
}

/// Null when the file does not exist. `max`: the most bytes it may have.
fn read(ctx: *Context, parts: []const []const u8, max: usize) !?[]const u8 {
    const path = try std.fs.path.join(ctx.arena, parts);
    var file = shared.regular_file.open(ctx.io, path, .{ .follow_symlinks = false }) catch |e| return if (e == error.FileNotFound) null else e;
    defer file.close(ctx.io);
    return try shared.regular_file.readOpenAlloc(ctx.io, file, ctx.arena, max + 1);
}

/// The path that a file of git names, which is all that is in it.
fn resolve(ctx: *Context, dir: []const u8, text: []const u8) !?[]const u8 {
    const name = std.mem.trimEnd(u8, text, "\r\n");
    if (name.len == 0 or name.len > std.Io.Dir.max_path_bytes or std.mem.indexOfAny(u8, name, "\x00\n") != null) return null;
    return state_guard.realPath(ctx.arena, ctx.io, try std.fs.path.resolvePosix(ctx.arena, &.{ dir, name }));
}
```

Patch `src/tools/search/walk.zig`:

```diff
--- a/src/tools/search/walk.zig
+++ b/src/tools/search/walk.zig
@@ -270,6 +270,11 @@ pub const Walker = struct {
 pub fn readFileNoFollow(io: std.Io, abs: []const u8, gpa: std.mem.Allocator, max_bytes: usize, guard: ?*state_guard.Guard) !?[]u8 {
     var file = try regular_file.open(io, abs, .{ .follow_symlinks = false });
     defer file.close(io);
+    return readOpenFile(io, file, gpa, max_bytes, guard);
+}
+
+/// `readFileNoFollow` for a file that `regular_file.open` opened.
+pub fn readOpenFile(io: std.Io, file: std.Io.File, gpa: std.mem.Allocator, max_bytes: usize, guard: ?*state_guard.Guard) !?[]u8 {
     if (guard) |g| try g.checkOpened(file);
     const st = try file.stat(io);
     if (st.size > max_bytes) return null;
```

Patch `src/tools/search_tools.zig`:

```diff
--- a/src/tools/search_tools.zig
+++ b/src/tools/search_tools.zig
@@ -5,6 +5,7 @@
 //! cap, the regex work budget, or `ctx.cancel`.
 const std = @import("std");
 const shared = @import("../shared/shared.zig");
+const permissions = @import("../permissions/permissions.zig");
 const tool = @import("tool.zig");
 const file_tools = @import("file_tools.zig");
 const regex = @import("search/regex.zig");
@@ -98,6 +99,40 @@ fn display(base: Base, e: walk.Entry) []const u8 {
     return if (base.in_root) e.rel else e.abs;
 }
 
+/// Leaves out what `Context.policy` says, and for `grep` files with a secret's name.
+const Rules = struct {
+    ctx: *Context,
+    /// Where the walk starts, as given and with symlinks resolved.
+    start: []const u8,
+    real: []const u8,
+    contents: bool,
+    left_out: usize = 0,
+
+    fn init(ctx: *Context, abs: []const u8, path: []const u8, contents: bool) !Rules {
+        const dir = try std.Io.Dir.cwd().openDir(ctx.io, abs, .{});
+        defer dir.close(ctx.io);
+        try file_tools.checkDecided(ctx, abs, path, .real, .{ .handle = dir.handle, .flags = .{ .nonblocking = false } });
+        var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
+        return .{ .ctx = ctx, .start = abs, .real = try ctx.arena.dupe(u8, buf[0..try dir.realPath(ctx.io, &buf)]), .contents = contents };
+    }
+
+    fn hide(r: *Rules, e: walk.Entry) !bool {
+        const p = r.ctx.policy orelse return false;
+        // Nothing below the start is a symlink.
+        const rest = std.mem.trimStart(u8, e.abs[r.start.len..], "/");
+        var buf: [2 * std.Io.Dir.max_path_bytes]u8 = undefined;
+        const real = std.fmt.bufPrint(&buf, "{s}/{s}", .{ std.mem.trimEnd(u8, r.real, "/"), rest }) catch return true;
+        const secret = r.contents and (permissions.danger.secretFile(e.abs, p.places.home) or permissions.danger.secretFile(real, p.places.real_home));
+        const hidden = secret or permissions.decide.leavesOut(p.*, .{ .given = e.abs, .real = real, .inside = true, .folder = e.kind == .dir }, r.contents);
+        if (hidden) r.left_out += 1;
+        return hidden;
+    }
+
+    fn note(r: *const Rules, wr: *std.Io.Writer) !void {
+        if (r.left_out > 0) try wr.print("[left out: {d} {s}]\n", .{ r.left_out, if (r.contents) "secret files, or files that a permission rule covers; read one by its name to ask the user" else "paths that a permission rule denies" });
+    }
+};
+
 fn cancelled(ctx: *Context) bool {
     return ctx.cancel.load(.monotonic);
 }
@@ -143,6 +178,7 @@ fn globWith(ctx: *Context, args: std.json.Value, limits: Limits) anyerror!Output
     w.cancel = ctx.cancel;
     w.max_ignore_work = limits.ignore_work;
     w.guard = &guard;
+    var rules = try Rules.init(ctx, abs, shown_path, false);
     var gm: GlobMeter = .{ .limit = limits.glob_work };
     var hits: std.ArrayList(Hit) = .empty;
     const cwd = std.Io.Dir.cwd();
@@ -151,6 +187,7 @@ fn globWith(ctx: *Context, args: std.json.Value, limits: Limits) anyerror!Output
             if (gm.over) break;
             continue;
         }
+        if (try rules.hide(e)) continue;
         const mtime: i96 = if (cwd.statFile(ctx.io, e.abs, .{ .follow_symlinks = false })) |s| s.mtime.nanoseconds else |err| if (err == error.Canceled) return err else 0;
         const shown = display(base, e);
         const p = if (e.kind == .dir) try std.fmt.allocPrint(ctx.arena, "{s}/", .{shown}) else try ctx.arena.dupe(u8, shown);
@@ -169,6 +206,7 @@ fn globWith(ctx: *Context, args: std.json.Value, limits: Limits) anyerror!Output
     if (hits.items.len > shown_n) try out.writer.print("[{d} more not shown]\n", .{hits.items.len - shown_n});
     if (hits.items.len == 0 and !gm.over) try out.writer.print("no paths match {s}\n", .{a.pattern});
     if (gm.over) try out.writer.writeAll(glob_limit_note);
+    try rules.note(&out.writer);
     try walkNotes(&out.writer, &w);
     if (w.cancelled) return .{ .text = out.written(), .status = .cancelled };
     return .{ .text = out.written() };
@@ -230,11 +268,11 @@ const Search = struct {
     }
 
     /// Searches one file; skips it if unreadable, too large, or binary. `state_guard.Error` for
-    /// one that is private.
-    fn file(s: *Search, abs: []const u8, shown: []const u8) !void {
+    /// one that is private. `named`: the path, when the call named the file itself.
+    fn file(s: *Search, abs: []const u8, shown: []const u8, named: ?[]const u8) !void {
         const gpa = s.ctx.gpa;
-        const bytes = (walk.readFileNoFollow(s.ctx.io, abs, gpa, max_grep_file_bytes, s.guard) catch |e| switch (e) {
-            error.OutOfMemory, error.Canceled, error.PrivateState, error.Undecided => return e,
+        const bytes = (s.read(abs, named) catch |e| switch (e) {
+            error.OutOfMemory, error.Canceled, error.PrivateState, error.Undecided, error.PathDenied => return e,
             else => return,
         }) orelse return;
         defer gpa.free(bytes);
@@ -265,6 +303,14 @@ const Search = struct {
         }
     }
 
+    fn read(s: *Search, abs: []const u8, named: ?[]const u8) !?[]u8 {
+        if (named == null) return walk.readFileNoFollow(s.ctx.io, abs, s.ctx.gpa, max_grep_file_bytes, s.guard);
+        var f = try shared.regular_file.open(s.ctx.io, abs, .{ .follow_symlinks = false });
+        defer f.close(s.ctx.io);
+        try file_tools.checkDecided(s.ctx, abs, named.?, .real, f);
+        return walk.readOpenFile(s.ctx.io, f, s.ctx.gpa, max_grep_file_bytes, s.guard);
+    }
+
     fn lowered(s: *Search, line: []const u8) ![]const u8 {
         s.line_buf.clearRetainingCapacity();
         try s.line_buf.ensureTotalCapacity(s.ctx.gpa, line.len);
@@ -352,19 +398,22 @@ fn grepWith(ctx: *Context, args: std.json.Value, limits: Limits) anyerror!Output
     defer s.line_buf.deinit(ctx.gpa);
 
     var w: ?walk.Walker = null;
+    var rules: ?Rules = null;
     if (st.kind == .directory) {
         const base = baseOf(ctx, abs);
         w = walk.Walker.init(ctx.arena, ctx.gpa, ctx.io, base.walk_root, base.sub);
         w.?.cancel = ctx.cancel;
         w.?.max_ignore_work = limits.ignore_work;
         w.?.guard = &guard;
+        rules = try Rules.init(ctx, abs, shown_path, true);
         while (try w.?.next()) |e| {
             if (e.kind != .file) continue;
             if (a.include) |inc| if (!includeMatches(&gm, inc, relToStart(base, e.rel))) {
                 if (gm.over) break;
                 continue;
             };
-            s.file(e.abs, display(base, e)) catch |err| switch (err) {
+            if (try rules.?.hide(e)) continue;
+            s.file(e.abs, display(base, e), null) catch |err| switch (err) {
                 error.PrivateState => w.?.skipped_private = true,
                 error.Undecided => w.?.skipped_unknown = true,
                 else => return err,
@@ -376,13 +425,14 @@ fn grepWith(ctx: *Context, args: std.json.Value, limits: Limits) anyerror!Output
         return file_tools.notRegular(ctx, shown_path);
     } else {
         const shown = if (baseOf(ctx, abs).in_root) baseOf(ctx, abs).sub else abs;
-        s.file(abs, shown) catch |e| return file_tools.refusePrivate(ctx, shown_path, e);
+        s.file(abs, shown, shown_path) catch |e| return file_tools.refusePrivate(ctx, shown_path, e);
     }
 
     if (gm.over) try out.writer.writeAll(glob_limit_note);
     if (s.results == 0 and !s.was_cancelled and !s.out_of_budget and !gm.over) try out.writer.print("no matches for {s}\n", .{a.pattern});
     if (s.results >= s.max_results) try out.writer.print("[stopped at {d} results; narrow the pattern or path, or raise max_results]\n", .{s.max_results});
     if (s.out_of_budget) try out.writer.writeAll("[search stopped: regex work limit reached; use a simpler pattern or a narrower path]\n");
+    if (rules) |*r| try r.note(&out.writer);
     if (w) |*wk| try limitNotes(&out.writer, wk);
     if (s.was_cancelled) {
         try out.writer.writeAll("[cancelled]\n");
```

Patch `src/tools/shell_tool.zig`:

```diff
--- a/src/tools/shell_tool.zig
+++ b/src/tools/shell_tool.zig
@@ -32,7 +32,7 @@ pub const tool: Tool = .{
     .run = run,
 };
 
-const Args = struct {
+pub const Args = struct {
     command: ?[]const u8 = null,
     timeout_ms: ?i64 = null,
     background: bool = false,
@@ -83,11 +83,13 @@ fn run(ctx: *Context, args: std.json.Value) anyerror!Output {
         return .{ .text = try std.fmt.allocPrint(ctx.arena, "started job {d}; use shell action=status id={d} to see its output, action=stop id={d} to end it", .{ id, id, id }) };
     }
 
+    var git_env: ?std.process.Environ.Map = if (ctx.git_dir) |d| try gitEnv(ctx, d) else null;
+    defer if (git_env) |*m| m.deinit();
     const timeout: u64 = @intCast(std.math.clamp(a.timeout_ms orelse default_timeout_ms, 1, max_timeout_ms));
     const r = try shared.process.run(ctx.gpa, ctx.io, .{
         .argv = argv,
         .cwd = ctx.root,
-        .env = ctx.env,
+        .env = if (git_env) |*m| m else ctx.env,
         .timeout_ms = timeout,
         .cancel = ctx.cancel,
         .max_output_bytes = max_output_bytes,
@@ -107,8 +109,24 @@ fn run(ctx: *Context, args: std.json.Value) anyerror!Output {
     };
 }
 
+/// The environment in which git uses the repository that was checked, whatever it would find by
+/// itself, and writes nothing to it.
+fn gitEnv(ctx: *Context, git_dir: []const u8) !std.process.Environ.Map {
+    var m = try ctx.env.clone(ctx.gpa);
+    errdefer m.deinit();
+    try m.put("GIT_DIR", git_dir);
+    try m.put("GIT_WORK_TREE", ctx.root);
+    try m.put("GIT_OPTIONAL_LOCKS", "0");
+    // After the settings that the user's environment already has.
+    const n = std.fmt.parseInt(u16, ctx.env.get("GIT_CONFIG_COUNT") orelse "0", 10) catch 0;
+    try m.put(try std.fmt.allocPrint(ctx.arena, "GIT_CONFIG_KEY_{d}", .{n}), "diff.autoRefreshIndex");
+    try m.put(try std.fmt.allocPrint(ctx.arena, "GIT_CONFIG_VALUE_{d}", .{n}), "false");
+    try m.put("GIT_CONFIG_COUNT", try std.fmt.allocPrint(ctx.arena, "{d}", .{@as(u32, n) + 1}));
+    return m;
+}
+
 /// `$SHELL` when it is an absolute path, else `/bin/sh`.
-fn shellPath(env: *const std.process.Environ.Map) []const u8 {
+pub fn shellPath(env: *const std.process.Environ.Map) []const u8 {
     const s = env.get("SHELL") orelse return "/bin/sh";
     return if (s.len > 0 and s[0] == '/') s else "/bin/sh";
 }
```

Put this at the top of `src/tools/targets.zig`, above the tests:

```zig
//! What a tool call touches, and all that has to be known about it for a decision: real paths,
//! whether they are secret or private, what a command would do. Everything is read from disk
//! here, so that `permissions.decide` needs no I/O.
const std = @import("std");
const shared = @import("../shared/shared.zig");
const permissions = @import("../permissions/permissions.zig");
const tool = @import("tool.zig");
const patch = @import("patch.zig");
const registry = @import("registry.zig");
const shell_tool = @import("shell_tool.zig");
const state_guard = @import("state_guard.zig");
const git_files = @import("git_files.zig");
const chat = shared.chat;
const command = permissions.command;
const danger = permissions.danger;
const Context = tool.Context;
const Target = permissions.Target;
const Places = permissions.patterns.Places;

pub const Facts = struct {
    targets: []const Target = &.{},
    /// For `Context.decided`.
    paths: []const tool.Decided = &.{},
    /// For `Context.git_dir`, when the command runs because it is read-only.
    git_dir: ?[]const u8 = null,
};

/// Most words of a command whose files are looked at; of all others only the name counts.
const max_looked_at = 4096;

/// The project and the user's home folder, with symlinks resolved. All in `arena`.
pub fn places(arena: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, root: []const u8) !Places {
    const home = if (env.get("HOME")) |h| (if (h.len > 0 and h[0] == '/') try std.fs.path.resolvePosix(arena, &.{h}) else null) else null;
    return .{
        .root = try arena.dupe(u8, root),
        .real_root = try state_guard.realPath(arena, io, root) orelse try arena.dupe(u8, root),
        .home = home,
        .real_home = if (home) |h| try state_guard.realPath(arena, io, h) orelse h else null,
    };
}

/// No targets for a call that only keeps books, and for one whose arguments the tool will
/// refuse. Fails only with `error.OutOfMemory` and `error.Canceled`.
pub fn collect(ctx: *Context, at: Places, t: tool.Tool, call: chat.ToolCall) error{ OutOfMemory, Canceled }!Facts {
    return collectAny(ctx, at, t, call) catch |e| switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        error.Canceled => error.Canceled,
        // The arguments: the tool tells what is wrong with them.
        error.InvalidArguments, error.InvalidPatch => .{},
        // Not known what it touches: that is for the user to decide.
        else => .{ .targets = try ctx.arena.dupe(Target, &.{.{ .text = t.name, .subject = .other }}) },
    };
}

fn collectAny(ctx: *Context, at: Places, t: tool.Tool, call: chat.ToolCall) !Facts {
    var c: Collector = .{ .ctx = ctx, .at = at, .guard = try state_guard.Guard.init(ctx.arena, ctx.io, ctx.env, ctx.mounts) };
    if (call.args_json.len > registry.max_args_bytes) return .{};
    const args = std.json.parseFromSliceLeaky(std.json.Value, ctx.arena, call.args_json, .{}) catch |e| return if (e == error.OutOfMemory) e else .{};
    if (args != .object) return .{};
    const is = struct {
        fn f(x: tool.Tool, names: []const []const u8) bool {
            return command.isOneOf(names, x.name);
        }
    }.f;
    if (is(t, &.{"read"})) {
        try c.path(false, (try tool.decodeArgs(struct { path: []const u8 }, ctx, args)).path, true);
    } else if (is(t, &.{ "glob", "grep" })) {
        try c.path(false, (try tool.decodeArgs(struct { path: ?[]const u8 = null }, ctx, args)).path orelse ".", true);
    } else if (is(t, &.{ "write", "edit" })) {
        try c.path(true, (try tool.decodeArgs(struct { path: []const u8 }, ctx, args)).path, true);
    } else if (is(t, &.{"apply_patch"})) {
        const text = (try tool.decodeArgs(struct { patch: []const u8 }, ctx, args)).patch;
        if (text.len > patch.max_patch_bytes) return .{};
        var diag: patch.Diag = .{};
        for (try patch.parseDiag(ctx.arena, text, &diag)) |op| switch (op) {
            .add => |x| try c.path(true, x.path, true),
            .delete => |p| try c.path(true, p, false),
            .update => |x| {
                try c.path(true, x.path, x.move_to == null);
                if (x.move_to) |to| try c.path(true, to, true);
            },
        };
    } else if (is(t, &.{"shell"})) {
        const a = try tool.decodeArgs(shell_tool.Args, ctx, args);
        if (!std.mem.eql(u8, a.action, "run")) return .{};
        const text = a.command orelse return .{};
        if (text.len == 0 or text.len > shell_tool.max_command_bytes) return .{};
        try c.line(text, a.background);
    } else if (is(t, &.{ "web_fetch", "web_search" })) {
        const url = if (args.object.get("url")) |u| (if (u == .string) u.string else "") else "";
        try c.targets.append(ctx.arena, .{ .text = url, .subject = .{ .web = try shared.net.siteOf(ctx.arena, url) orelse "" } });
    } else switch (t.effect) {
        .read, .meta => {},
        .write, .exec, .net => try c.targets.append(ctx.arena, .{ .text = t.name, .subject = .other }),
    }
    return .{ .targets = c.targets.items, .paths = c.paths.items, .git_dir = c.git_dir };
}

const Collector = struct {
    ctx: *Context,
    at: Places,
    guard: state_guard.Guard,
    targets: std.ArrayList(Target) = .empty,
    paths: std.ArrayList(tool.Decided) = .empty,
    git_dir: ?[]const u8 = null,
    looked_at: usize = 0,

    /// `through`: a symlink at the end is followed. False when the link itself is removed.
    fn path(c: *Collector, edit: bool, text: []const u8, through: bool) !void {
        const a = c.ctx.arena;
        // As `file_tools.resolve` refuses them.
        if (text.len == 0 or text.len > std.Io.Dir.max_path_bytes or std.mem.indexOfScalar(u8, text, 0) != null) return error.InvalidArguments;
        const abs = try c.absolute(text);
        if (abs.len > std.Io.Dir.max_path_bytes) return error.InvalidArguments;
        const followed = try state_guard.realPath(a, c.ctx.io, abs);
        const folder = try state_guard.realPath(a, c.ctx.io, std.fs.path.dirnamePosix(abs) orelse "/");
        const place = if (folder) |f| try std.fs.path.join(a, &.{ f, std.fs.path.basenamePosix(abs) }) else null;
        const real = if (through) followed else place;
        var p: Target.Path = .{ .given = abs, .real = real orelse abs, .inside = false };
        if (real) |r| p.inside = c.inside(r) and !(edit and c.homeIsProject());
        if (edit) p.guarded = permissions.patterns.guarded(abs) or permissions.patterns.guarded(p.real);
        if (std.Io.Dir.cwd().statFile(c.ctx.io, abs, .{})) |st| {
            p.folder = st.kind == .directory;
        } else |e| if (e == error.Canceled) return e;
        // A link that is removed leaves the file that it leads to alone, but a move reads it.
        const is_secret = c.secret(abs) or c.secret(p.real) or (if (followed) |f| c.secret(f) else false);
        try c.targets.append(a, .{
            .text = text,
            .danger = if (is_secret) "secret file" else null,
            .subject = if (edit) .{ .edit = p } else .{ .read = p },
        });
        try c.paths.append(a, .{ .abs = abs, .real = followed, .place = place });
    }

    fn absolute(c: *Collector, text: []const u8) ![]const u8 {
        return std.fs.path.resolvePosix(c.ctx.arena, &.{ c.ctx.root, text });
    }

    fn inside(c: *const Collector, real: []const u8) bool {
        return permissions.patterns.below(real, c.at.real_root) != null;
    }

    /// The project is the home folder or one above it.
    fn homeIsProject(c: *const Collector) bool {
        if (std.mem.eql(u8, c.at.real_root, "/")) return true;
        return c.inside(c.at.real_home orelse return false);
    }

    fn secret(c: *const Collector, abs: []const u8) bool {
        return danger.secretFile(abs, c.at.home) or danger.secretFile(abs, c.at.real_home);
    }

    fn line(c: *Collector, text: []const u8, background: bool) !void {
        const a = c.ctx.arena;
        const all = try command.all(a, text);
        const known_shell = command.isOneOf(&.{ "sh", "bash", "dash", "ksh", "zsh" }, command.baseName(shell_tool.shellPath(c.ctx.env)));
        const plain = if (known_shell) try command.plain(a, text, c.at.home) else null;
        var why = danger.ofLine(all);
        if (why == null) why = for (all.every) |x| {
            if (try c.namesPrivate(x)) |w| break w;
        } else null;
        // `plain` has the home folder in place of `~`.
        if (why == null) if (plain) |list| for (list) |x| if (try c.namesPrivate(x)) |w| {
            why = w;
            break;
        };
        var out: Target.Command = .{ .all = all.every, .parsed = all.parsed };
        if (plain) |list| {
            if (list.len == 1) {
                out.plain = list[0].words;
                out.operands_inside = try c.operandsInside(list[0]);
            }
            if (why == null and !background) out.read_only = try c.readOnly(list);
        }
        try c.targets.append(a, .{ .text = text, .danger = why, .subject = .{ .command = out } });
    }

    fn namesPrivate(c: *Collector, x: command.Simple) !?[]const u8 {
        for (x.words) |w| if (try c.wordPrivate(w)) |why| return why;
        for (x.assignments) |w| if (try c.wordPrivate(w)) |why| return why;
        for (x.redirects) |r| if (try c.wordPrivate(r.target)) |why| return why;
        return null;
    }

    /// The word, and each part of it after a `:` or `=`.
    fn wordPrivate(c: *Collector, word: []const u8) !?[]const u8 {
        var rest = word;
        while (true) {
            if (try c.namePrivate(rest)) |why| return why;
            const at = std.mem.indexOfAny(u8, rest, ":=") orelse return null;
            rest = rest[at + 1 ..];
        }
    }

    fn namePrivate(c: *Collector, name_: []const u8) !?[]const u8 {
        if (name_.len == 0) return null;
        const a = c.ctx.arena;
        const name = name: {
            const home = c.at.home orelse break :name name_;
            for ([_][]const u8{ "~", "$HOME" }) |h| if (std.mem.startsWith(u8, name_, h)) {
                const rest = name_[h.len..];
                if (rest.len > 0 and rest[0] == '/') break :name try std.mem.concat(a, u8, &.{ home, rest });
            };
            break :name name_;
        };
        if (c.secret(name)) return "secret file";
        // Not a path that the system would open.
        if (name.len > std.Io.Dir.max_path_bytes or std.mem.indexOfScalar(u8, name, 0) != null) return null;
        if (c.looked_at == max_looked_at) return null;
        c.looked_at += 1;
        const abs = try c.absolute(name);
        if (c.secret(abs)) return "secret file";
        if (try state_guard.realPath(a, c.ctx.io, abs)) |r| if (c.secret(r)) return "secret file";
        const private = c.guard.covers(abs) catch |e| switch (e) {
            error.OutOfMemory, error.Canceled => return e,
            else => false, // a commit message, for example
        };
        return if (private) state_guard.private_state else null;
    }

    /// Whether `text` is in the project. `what`: null when it is not there or cannot be examined.
    fn examine(c: *Collector, text: []const u8, what: *?std.Io.File.Kind) !bool {
        what.* = null;
        const abs = try c.absolute(text);
        const real = try state_guard.realPath(c.ctx.arena, c.ctx.io, abs) orelse return false;
        if (!c.inside(real)) return false;
        if (std.Io.Dir.cwd().statFile(c.ctx.io, abs, .{})) |st| {
            what.* = st.kind;
            return true;
        } else |e| return switch (e) {
            error.Canceled => e,
            error.FileNotFound, error.NotDir => true,
            else => false,
        };
    }

    /// For the approval of a program with any files of the project.
    fn operandsInside(c: *Collector, x: command.Simple) !bool {
        var kind: ?std.Io.File.Kind = null;
        // Knows which operand of `grep` is the pattern.
        if (try permissions.read_only.judge(c.ctx.arena, &.{x})) |f| if (!f.git) {
            for (f.paths) |p| if (!try c.examine(p.text, &kind)) return false;
            return true;
        };
        var operands = false;
        var only_operands = false;
        for (x.words[1..]) |w| {
            const option = w.len > 1 and w[0] == '-' and !only_operands;
            if (option and std.mem.eql(u8, w, "--")) {
                only_operands = true;
                if (!operands) continue;
            } else if (option) {
                // A value that is part of the word: `-flist`, `--file=list`.
                const from = if (w[1] == '-') (std.mem.indexOfScalar(u8, w, '=') orelse w.len - 1) + 1 else 2;
                const to = if (w[1] == '-') @min(from + 1, w.len) else w.len;
                for (from..to) |k| if (!try c.examine(w[k..], &kind)) return false;
                // `-f/etc/x`, `--file=/etc/x`, and a file with the names of others.
                if (std.mem.indexOfScalar(u8, w, '/') != null or std.mem.startsWith(u8, w, "--files0")) return false;
                if (std.mem.indexOf(u8, w, "..") != null) return false;
                // Some systems read no options after the first operand.
                if (!operands) continue;
            }
            operands = true;
            if (!try c.examine(w, &kind)) return false;
        }
        return true;
    }

    fn readOnly(c: *Collector, list: []const command.Simple) !bool {
        const f = try permissions.read_only.judge(c.ctx.arena, list) orelse return false;
        for (f.paths) |p| {
            var kind: ?std.Io.File.Kind = null;
            if (!try c.examine(p.text, &kind)) return false;
            if (kind) |k| if (k != .file and !(k == .directory and p.folder_allowed)) return false;
        }
        for (f.programs) |name| if (!try c.programOutside(name)) return false;
        if (f.git) c.git_dir = try git_files.check(c.ctx, c.at.real_root) orelse return false;
        return true;
    }

    /// Whether the shell finds the program `name`, and not in the project.
    fn programOutside(c: *Collector, name: []const u8) !bool {
        const a = c.ctx.arena;
        var dirs = std.mem.splitScalar(u8, c.ctx.env.get("PATH") orelse return false, ':');
        while (dirs.next()) |dir| {
            if (dir.len == 0 or dir[0] != '/') return false; // depends on the folder it runs in
            const file = try std.fs.path.join(a, &.{ dir, name });
            std.Io.Dir.cwd().access(c.ctx.io, file, .{ .execute = true }) catch |e| if (e == error.Canceled) return e else continue;
            const real = try state_guard.realPath(a, c.ctx.io, file) orelse return false;
            const real_dir = try state_guard.realPath(a, c.ctx.io, dir) orelse return false;
            return !c.inside(real) and !c.inside(real_dir);
        }
        return false;
    }
};
```

Patch `src/tools/tool.zig`:

```diff
--- a/src/tools/tool.zig
+++ b/src/tools/tool.zig
@@ -53,6 +53,13 @@ pub const Context = struct {
     fetches: *FetchJobs,
     mounts: *Mounts,
     asker: ?Asker,
+    /// The paths that a decision was made about, as they were then. A file tool fails when
+    /// it opens something else under one of them.
+    decided: []const Decided = &.{},
+    /// What a walk must respect; null outside of turns.
+    policy: ?*const permissions.decide.Policy = null,
+    /// The repository that was checked, for a git command that runs because it only reads.
+    git_dir: ?[]const u8 = null,
     /// Set by `Registry.execute` when the tool ended with `error.Canceled`, and by a tool that
     /// got it and returns a result all the same: the task that ran it was cancelled, and
     /// `std.Io` will not report that again.
@@ -61,6 +68,15 @@ pub const Context = struct {
     arg_error: []const u8 = "",
 };
 
+pub const Decided = struct {
+    /// As `file_tools.resolve` gives it.
+    abs: []const u8,
+    /// With symlinks resolved. Null when that could not be done.
+    real: ?[]const u8,
+    /// The same, but for a symlink at the end: what a delete removes.
+    place: ?[]const u8,
+};
+
 pub const Output = struct {
     text: []const u8,
     status: chat.ToolStatus = .ok,
```

- [ ] **Step 4: Run the tests.**

Run: `task test`
Expected: exit 0, with `R12: what is called read-only changes nothing, in every shell` and `R13: a git command that was judged read-only starts nothing and leaves the index alone`.

- [ ] **Step 5: Check everything and commit.**

Run: `task ci`
Expected: exit 0.

```bash
git add -A && git status --short
git commit -m "feat(tools): find out what a call touches before it is decided"
```

### Task 9: The gate, the loop and `cx ask`

**Implements:** R1, R3 (`cx ask --mode`), R5, R8, R14 (offers and answers), R18, R23

**Files:**
- Create: `src/agent/gate.zig`, `tests/e2e/permissions.zig`
- Modify: `src/agent/agent.zig`, `src/agent/loop.zig` (`runBatch`, `decide` becomes `judge` and `ask`, `runOne`), `src/agent/surface.zig`, `src/agent/test_loop.zig`, `src/cli/ask_cmd.zig` (`parseAskArgs`, the surface), `src/permissions/permissions.zig`, `src/runtime/runtime.zig` (`Runtime`, `init`, `deinit`), `src/tools/registry.zig`, `src/ui/app.zig`, `src/ui/bridge.zig` (`Answer`, `askPermission`, `pushPermission`), `src/ui/run.zig`, `tests/e2e/e2e.zig`
- Test: `src/agent/gate.zig`, `src/agent/loop.zig`, `src/ui/bridge.zig`, `tests/e2e/permissions.zig`

**Interfaces:**
- Consumes: `src/tools/targets.zig`: `pub const Facts = struct`; `pub fn places(arena: std.mem.Allocator, io: std.Io, env: *const std.process.Environ.Map, root: []const u8) !Places`; `pub fn collect(ctx: *Context, at: Places, t: tool.Tool, call: chat.ToolCall) error{ OutOfMemory, Canceled }!Facts`; `src/permissions/state.zig`: `pub const State = struct`; `pub fn policy(s: *State, arena: std.mem.Allocator) std.mem.Allocator.Error!decide_mod.Policy`; `pub fn remember(s: *State, scope: Scope, a: Approval) !void`; `pub fn load(s: *State) !void`; `src/permissions/suggest.zig`: `pub fn offers(arena: std.mem.Allocator, p: decide_mod.Policy, targets: []const Target, v: decide_mod.Verdict) std.mem.Allocator.Error!Offers`; `pub fn text(arena: std.mem.Allocator, a: Approval) std.mem.Allocator.Error![]const u8`; `config.Loaded.user_rules` and `project_rules`
- Produces:
  - `src/agent/gate.zig`: `pub const Judged = struct`; `pub fn judge(state: *permissions.State, ctx: *tools.Context, tool: tools.Tool, call: chat.ToolCall) error{ OutOfMemory, Canceled }!Judged`; `pub const Answer = union(enum)`; `pub fn settle(arena: std.mem.Allocator, state: *permissions.State, s: surface.Surface, yes: bool, j: *const Judged, call: chat.ToolCall, preview: ?tools.Preview) std.mem.Allocator.Error!Answer`; `pub fn storeErrorText(e: anyerror) []const u8`
  - `src/agent/surface.zig`: `pub const Decision = enum { allow, deny, deny_noninteractive, allow_session, allow_project };`; `pub const Ask = struct`; `pub fn askPermission(self: Surface, ask: Ask) Decision`; `pub fn onNotice(self: Surface, text: []const u8) void`. `agent.Ask` and `agent.storeErrorText` in the front door
  - `agent.Turn.permissions: *permissions.State`; `Runtime.permissions: permissions.State`
  - `src/ui/bridge.zig`: `Answer` also has `allow_session` and `allow_project`; the item `permission` has `reason`, `session`, `project`; there is an item `notice: []const u8`

**Know this first:**
- A call is judged and settled in the order of the batch. Before a question, the reads that already run are waited for (`drain`), because an answer can take minutes.
- `judge` runs with cancellation unblocked: collecting facts waits for the disk. `error.Canceled` becomes `Turn.cancel`.
- `Judged` lives in the slot's arena, because the tool uses `decided` and `policy` while it runs. Previews have their own arena, which is freed as soon as the question is answered.
- `--yes` does not run a call whose reason is `danger` or `unverified`. `--mode full-access` removes the first, nothing the second.
- The UI does not offer `a` and `p` yet. Until Task 11 its prompt shows `y` and `n` as before.
- **Behaviour change:** reading outside the project, and secret files, now need an answer. Scripts with `cx ask` that do either need `--yes` or `--mode full-access`. The commit message says so.

- [ ] **Step 1: Write the failing tests.**

Create `src/agent/gate.zig` with its tests:

```zig
test "R8: what a denied result says" {
    var s = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer s.deinit();
    const a = s.allocator();
    const long: [300]u8 = @splat('p');
    const text = try projectRuleText(a, .{ .tool = .shell, .pattern = "\x1b[2J" ++ &long, .action = .deny });
    try std.testing.expect(std.mem.indexOfScalar(u8, text, 0x1b) == null);
    try std.testing.expect(std.mem.indexOf(u8, text, "deny shell: \\x1b[2Jppp") != null);
    try std.testing.expect(text.len < 300 and std.mem.endsWith(u8, text, "ppp): this call did not run"));
}

const LoopHarness = @import("test_loop.zig").LoopHarness;
const loop = @import("loop.zig");

/// Answers from a list and keeps what it was asked.
const Asked = struct {
    answers: []const surface.Decision,
    n: usize = 0,
    reasons: [8][64]u8 = undefined,
    lens: [8]usize = @splat(0),
    offered: [8]bool = @splat(false),
    notices: usize = 0,

    fn install(q: *Asked, t: *loop.Turn) *loop.Turn {
        t.surface.ctx = q;
        t.surface.onEventFn = event;
        t.surface.onToolStartFn = start;
        t.surface.onToolResultFn = result;
        t.surface.askPermissionFn = ask;
        t.surface.onNoticeFn = notice;
        return t;
    }
    fn event(_: *anyopaque, _: @import("../gateway/gateway.zig").Event) anyerror!void {}
    fn start(_: *anyopaque, _: chat.ToolCall) anyerror!void {}
    fn result(_: *anyopaque, _: chat.ToolResult) anyerror!void {}
    fn notice(ctx: *anyopaque, _: []const u8) void {
        const q: *Asked = @ptrCast(@alignCast(ctx));
        q.notices += 1;
    }
    fn ask(ctx: *anyopaque, a: surface.Ask) surface.Decision {
        const q: *Asked = @ptrCast(@alignCast(ctx));
        defer q.n += 1;
        const n = @min(a.reason.len, 64);
        @memcpy(q.reasons[q.n][0..n], a.reason[0..n]);
        q.lens[q.n] = n;
        q.offered[q.n] = a.session != null and a.project != null;
        return q.answers[q.n];
    }
    fn reason(q: *const Asked, i: usize) []const u8 {
        return q.reasons[i][0..q.lens[i]];
    }
};

inline fn toolCall(comptime name: []const u8, comptime args: []const u8) []const u8 {
    return "{\"tool_calls\":[{\"name\":\"" ++ name ++ "\",\"args\":" ++ args ++ "}]}\n";
}
const done_line = "{\"text\":\"ok\"}\n";

test "R14, R18: what was remembered runs the next time, but not what is dangerous" {
    const touch = toolCall("shell", "{\"command\":\"touch a\"}");
    const h = try LoopHarness.init(touch ++ touch ++ toolCall("shell", "{\"command\":\"touch .env\"}") ++ done_line, 10, tools.builtin(&.{}));
    defer h.deinit();
    var q: Asked = .{ .answers = &.{ .allow_project, .deny } };
    _ = try loop.runTurn(q.install(h.turn()), "go");
    try std.testing.expectEqual(@as(usize, 2), q.n);
    try std.testing.expect(q.offered[0] and !q.offered[1]);
    try std.testing.expectEqualStrings("", q.reason(0));
    try std.testing.expectEqualStrings("secret file", q.reason(1));
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqual(@as(usize, 1), (try h.permissions.policy(arena.allocator())).project_approvals.len);
}

test "R18: a call runs even when its approval cannot be stored, and the user is told" {
    const h = try LoopHarness.init(toolCall("shell", "{\"command\":\"touch a\"}") ++ done_line, 10, tools.builtin(&.{}));
    defer h.deinit();
    try h.tmp.dir.writeFile(h.io, .{ .sub_path = "home/permissions.json", .data = "broken" });
    var q: Asked = .{ .answers = &.{.allow_project} };
    _ = try loop.runTurn(q.install(h.turn()), "go");
    try std.testing.expectEqual(@as(usize, 1), q.notices);
    try h.tmp.dir.access(h.io, "repo/a", .{});
}

test "R6, R8, R23: --yes does not run what is dangerous, refused or unclear" {
    const Case = struct { command: []const u8, rules: []const permissions.Rule = &.{}, user: []const permissions.Rule = &.{}, mode: permissions.Mode = .ask, status: loop.TurnResult.Status = .done, says: []const u8 };
    const deny_push = [_]permissions.Rule{.{ .tool = .shell, .pattern = "git push *", .action = .deny }};
    for ([_]Case{
        .{ .command = "touch a", .says = "[exit code 0]" },
        .{ .command = "rm -rf nothing", .status = .denied_noninteractive, .says = denied_danger_text },
        .{ .command = "rm -rf nothing", .mode = .full_access, .says = "[exit code 0]" },
        .{ .command = "git push x", .rules = &deny_push, .mode = .full_access, .says = "(deny shell: git push *)" },
        .{ .command = "git push x", .user = &deny_push, .mode = .full_access, .says = denied_by_user_rule_text },
        .{ .command = "echo $(git push", .rules = &deny_push, .mode = .full_access, .status = .denied_noninteractive, .says = denied_unverified_text },
    }) |c| {
        errdefer std.debug.print("{s}\n", .{c.command});
        const script = try std.fmt.allocPrint(std.testing.allocator, "{{\"tool_calls\":[{{\"name\":\"shell\",\"args\":{{\"command\":\"{s}\"}}}}]}}\n{s}", .{ c.command, done_line });
        defer std.testing.allocator.free(script);
        const h = try LoopHarness.init(script, 10, tools.builtin(&.{}));
        defer h.deinit();
        h.yes = true;
        h.permissions.project_rules = c.rules;
        h.permissions.user_rules = c.user;
        h.permissions.setMode(c.mode);
        const r = try loop.runTurn(h.turn(), "go");
        try std.testing.expectEqual(c.status, r.status);
        try std.testing.expectEqual(@as(u32, 0), h.surface_state.asks);
        const said = h.history.items[2].tool_result.?.content;
        try std.testing.expect(std.mem.indexOf(u8, said, c.says) != null);
    }
}

test "R1, R5: a mode that changes during a turn decides the next call" {
    const write = toolCall("write", "{\"path\":\"a\",\"content\":\"x\"}");
    const h = try LoopHarness.init(write ++ toolCall("write", "{\"path\":\"b\",\"content\":\"x\"}") ++ done_line, 10, tools.builtin(&.{}));
    defer h.deinit();
    const S = struct {
        var state: *permissions.State = undefined;
        fn ask(ctx: *anyopaque, a: surface.Ask) surface.Decision {
            state.setMode(.accept_edits);
            return Asked.ask(ctx, a);
        }
    };
    S.state = &h.permissions;
    var q: Asked = .{ .answers = &.{.allow} };
    const t = q.install(h.turn());
    t.surface.askPermissionFn = S.ask;
    _ = try loop.runTurn(t, "go");
    try std.testing.expectEqual(@as(usize, 1), q.n);
    try h.tmp.dir.access(h.io, "repo/b", .{});
}

test "R10: a read that needs a question waits for the ones before it" {
    const h = try LoopHarness.init("{\"tool_calls\":[{\"name\":\"read\",\"args\":{\"path\":\"a\"}},{\"name\":\"read\",\"args\":{\"path\":\".env\"}},{\"name\":\"read\",\"args\":{\"path\":\"a\"}}]}\n" ++ done_line, 10, tools.builtin(&.{}));
    defer h.deinit();
    try h.tmp.dir.writeFile(h.io, .{ .sub_path = "repo/a", .data = "x" });
    try h.tmp.dir.writeFile(h.io, .{ .sub_path = "repo/.env", .data = "KEY=1" });
    var q: Asked = .{ .answers = &.{.deny} };
    _ = try loop.runTurn(q.install(h.turn()), "go");
    try std.testing.expectEqual(@as(usize, 1), q.n);
    const items = h.history.items;
    try std.testing.expectEqual(chat.ToolStatus.ok, items[2].tool_result.?.status);
    try std.testing.expectEqualStrings(denied_by_user_text, items[3].tool_result.?.content);
    try std.testing.expectEqual(chat.ToolStatus.ok, items[4].tool_result.?.status);
    try std.testing.expect(std.mem.indexOf(u8, try h.sessionLog(), "KEY=1") == null);
}
```

Patch `src/agent/loop.zig`:

```diff
--- a/src/agent/loop.zig
+++ b/src/agent/loop.zig
@@ -978,7 +990,7 @@ const TaskCancel = struct {
         return error.Late;
     }
     /// Waits like the UI does: a cancel of the task sets the flag and denies.
-    fn askBlock(ctx: *anyopaque, _: chat.ToolCall, _: ?tools.Preview) surface.Decision {
+    fn askBlock(ctx: *anyopaque, _: surface.Ask) surface.Decision {
         const h: *LoopHarness = @ptrCast(@alignCast(ctx));
         reached.set(h.io);
         h.io.sleep(.fromSeconds(20), .awake) catch h.cancel.store(true, .release);
```

Patch `src/permissions/permissions.zig`:

```diff
--- a/src/permissions/permissions.zig
+++ b/src/permissions/permissions.zig
@@ -20,14 +20,6 @@ pub const Target = types.Target;
 pub const max_rules = types.max_rules;
 pub const max_pattern_bytes = types.max_pattern_bytes;
 
-/// M1 default before rulesets (M2): reads and bookkeeping run; everything else asks.
-pub fn m1Default(effect: Effect) Decision {
-    return switch (effect) {
-        .read, .meta => .allow,
-        .write, .exec, .net => .ask,
-    };
-}
-
 test {
     std.testing.refAllDecls(@This());
     _ = @import("command_lex.zig");
```

Patch `src/tools/registry.zig`:

```diff
--- a/src/tools/registry.zig
+++ b/src/tools/registry.zig
@@ -364,14 +363,6 @@ test "todo replaces and renders the list" {
     try std.testing.expectEqualStrings("- [x] a\n- [ ] b\n", r.content);
 }
 
-test "m1Default permission table" {
-    try std.testing.expectEqual(permissions.Decision.allow, permissions.m1Default(.read));
-    try std.testing.expectEqual(permissions.Decision.allow, permissions.m1Default(.meta));
-    try std.testing.expectEqual(permissions.Decision.ask, permissions.m1Default(.write));
-    try std.testing.expectEqual(permissions.Decision.ask, permissions.m1Default(.exec));
-    try std.testing.expectEqual(permissions.Decision.ask, permissions.m1Default(.net));
-}
-
 test "fuzz: tool_args" {
     const Probe = struct {
         // One environment for the whole search: creating a session per input is too slow
```

Patch `src/ui/bridge.zig`:

```diff
--- a/src/ui/bridge.zig
+++ b/src/ui/bridge.zig
@@ -613,7 +633,7 @@ test "R14, R16: answers reach the one that asked, and only that one" {
     const call: chat.ToolCall = .{ .id = "7", .name = "edit", .args_json = "{\"path\":\"f\"}" };
     const preview: tools.Preview = .{ .files = &.{.{ .kind = .changed, .path = "f", .real = "/r", .old = "a\n", .new = "b\n", .replaces = true, .link_only = true }} };
 
-    var ask = try io.concurrent(agent.Surface.askPermission, .{ s, call, preview });
+    var ask = try io.concurrent(agent.Surface.askPermission, .{ s, agent.Ask{ .call = call, .preview = preview } });
     try h.until(1);
     const p = h.got.items[0].what.permission;
     try std.testing.expectEqualStrings("b\n", p.preview.?.files[0].new);
@@ -643,7 +663,7 @@ test "R11: a cancel ends the wait for an answer" {
     defer h.deinit();
     const s = h.b.surface();
     const io = std.testing.io;
-    var ask = try io.concurrent(agent.Surface.askPermission, .{ s, chat.ToolCall{ .id = "1", .name = "shell", .args_json = "{}" }, null });
+    var ask = try io.concurrent(agent.Surface.askPermission, .{ s, agent.Ask{ .call = .{ .id = "1", .name = "shell", .args_json = "{}" } } });
     try h.until(1);
     h.cancel.store(true, .release);
     try std.testing.expectEqual(agent.Decision.deny, ask.await(io));
@@ -652,7 +672,7 @@ test "R11: a cancel ends the wait for an answer" {
 
     // The task itself is cancelled: the turn has to hear of it.
     h.cancel.store(false, .release);
-    var again = try io.concurrent(agent.Surface.askPermission, .{ s, chat.ToolCall{ .id = "1", .name = "shell", .args_json = "{}" }, null });
+    var again = try io.concurrent(agent.Surface.askPermission, .{ s, agent.Ask{ .call = .{ .id = "1", .name = "shell", .args_json = "{}" } } });
     try h.until(3);
     try std.testing.expectEqual(agent.Decision.deny, again.cancel(io));
     try std.testing.expect(h.cancel.load(.acquire));
@@ -686,7 +706,7 @@ test "R11: a cancel that comes while a question is prepared or its answer is kep
         /// Whether the turn hears of the cancel.
         fn permission(h: *Harness) bool {
             const preview: tools.Preview = .{ .files = &.{.{ .kind = .changed, .path = "f", .old = "a\n", .new = "b\n" }} };
-            _ = h.b.surface().askPermission(.{ .id = "1", .name = "edit", .args_json = "{}" }, preview);
+            _ = h.b.surface().askPermission(.{ .call = .{ .id = "1", .name = "edit", .args_json = "{}" }, .preview = preview });
             io.checkCancel() catch return true;
             return h.cancel.load(.acquire);
         }
@@ -773,7 +793,7 @@ test "a call that uses an earlier call's id does not get its diff" {
         const h = try Harness.init();
         defer h.deinit();
         const s = h.b.surface();
-        var ask = try io.concurrent(agent.Surface.askPermission, .{ s, edit, preview });
+        var ask = try io.concurrent(agent.Surface.askPermission, .{ s, agent.Ask{ .call = edit, .preview = preview } });
         try h.until(1);
         try std.testing.expect(try h.b.answer(1, .allow));
         try std.testing.expectEqual(agent.Decision.allow, ask.await(io));
@@ -795,7 +815,7 @@ test "a permission request takes no text" {
     const h = try Harness.init();
     defer h.deinit();
     const io = std.testing.io;
-    var ask = try io.concurrent(agent.Surface.askPermission, .{ h.b.surface(), chat.ToolCall{ .id = "1", .name = "shell", .args_json = "{}" }, null });
+    var ask = try io.concurrent(agent.Surface.askPermission, .{ h.b.surface(), agent.Ask{ .call = .{ .id = "1", .name = "shell", .args_json = "{}" } } });
     defer _ = ask.cancel(io);
     try h.until(1);
     try std.testing.expect(!try h.b.answer(1, .{ .text = "yes" }));
@@ -810,7 +830,7 @@ test "a request takes one answer, also while it ends" {
     const Ask = struct {
         fn go(s: agent.Surface, done: *std.atomic.Value(bool)) agent.Decision {
             defer done.store(true, .release);
-            return s.askPermission(.{ .id = "1", .name = "shell", .args_json = "{}" }, null);
+            return s.askPermission(.{ .call = .{ .id = "1", .name = "shell", .args_json = "{}" } });
         }
     };
     for (1..200) |seq| {
@@ -858,6 +878,8 @@ test "R16: each of two questions in one reply keeps its own answer" {
     var state = tools.State.init(gpa);
     defer state.deinit(io);
     const registry = tools.Registry.init(&tools.meta_tools.list);
+    var perms: permissions.State = .init(gpa, io, .{ .home = base, .places = try tools.targets.places(a, io, &env, base) });
+    defer perms.deinit();
     var history: std.ArrayList(chat.Message) = .empty;
 
     const h = try Harness.init();
@@ -879,6 +901,7 @@ test "R16: each of two questions in one reply keeps its own answer" {
         .cwd = base,
         .yes = false,
         .tool_state = &state,
+        .permissions = &perms,
         .net = &net,
     };
     const answers = [_][]const u8{ "the-first-answer-is-blue", "the-second-answer-is-red" };
```

Patch `tests/e2e/e2e.zig`:

```diff
--- a/tests/e2e/e2e.zig
+++ b/tests/e2e/e2e.zig
@@ -296,6 +296,7 @@ test "mock: keeps serving after a malformed request and a connection without one
 
 test {
     _ = @import("providers.zig");
+    _ = @import("permissions.zig");
     _ = @import("ui.zig");
     _ = @import("leaving.zig");
 }
```

Create `tests/e2e/permissions.zig`:

```zig
//! Modes, rules and remembered approvals, through `cx ask` and the interactive UI.
const std = @import("std");
const H = @import("harness.zig");

const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const done = "{\"text\":\"Finished.\"}\n";

inline fn call(comptime name: []const u8, comptime args: []const u8) []const u8 {
    return "{\"tool_calls\":[{\"name\":\"" ++ name ++ "\",\"args\":" ++ args ++ "}]}\n";
}

fn contains(hay: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, hay, needle) != null;
}

test "R1, R3, R23: what runs in cx ask" {
    const ls = call("shell", "{\"command\":\"ls\"}");
    const edit = call("write", "{\"path\":\"new\",\"content\":\"x\"}");
    const hosts = call("read", "{\"path\":\"/etc/hosts\"}");
    const rm = call("shell", "{\"command\":\"rm -rf x\"}");
    const push = call("shell", "{\"command\":\"echo $(git push\"}");
    const deny_push = "{\"permissions\":[{\"tool\":\"shell\",\"pattern\":\"git push *\",\"action\":\"deny\"}]}";
    const Case = struct { script: []const u8, args: []const []const u8 = &.{}, code: u8, config: []const u8 = "{}", project: []const u8 = "{}" };
    for ([_]Case{
        .{ .script = ls, .code = 2 },
        .{ .script = ls, .args = &.{ "--mode", "auto" }, .code = 0 },
        .{ .script = ls, .config = "{\"permission_mode\":\"auto\"}", .code = 0 },
        .{ .script = ls, .config = "{\"permission_mode\":\"auto\"}", .args = &.{ "--mode", "ask" }, .code = 2 },
        .{ .script = ls, .project = "{\"permission_mode\":\"auto\",\"permissions\":[{\"tool\":\"shell\",\"action\":\"allow\"}]}", .code = 2 },
        .{ .script = edit, .args = &.{ "--mode", "accept-edits" }, .code = 0 },
        .{ .script = edit, .code = 2 },
        .{ .script = hosts, .code = 2 },
        .{ .script = hosts, .args = &.{"--yes"}, .code = 0 },
        .{ .script = rm, .args = &.{"--yes"}, .code = 2 },
        .{ .script = rm, .args = &.{ "--mode", "full-access" }, .code = 0 },
        .{ .script = push, .project = deny_push, .args = &.{"--yes"}, .code = 2 },
        .{ .script = push, .project = deny_push, .args = &.{ "--yes", "--mode", "full-access" }, .code = 2 },
    }, 0..) |c, i| {
        errdefer std.debug.print("case {d}\n", .{i});
        const script = try std.mem.concat(std.testing.allocator, u8, &.{ c.script, done });
        defer std.testing.allocator.free(script);
        const p = try H.Project.init(script);
        defer p.deinit();
        try p.tmp.dir.writeFile(p.io, .{ .sub_path = "home/config.jsonc", .data = c.config });
        try p.writeFile("cx.jsonc", c.project);
        try p.writeFile("x", "");
        const args = try std.mem.concat(p.arena.allocator(), []const u8, &.{ &.{"ask"}, c.args, &.{"go"} });
        const r = try p.run(args, null);
        try expectEqual(c.code, r.code);
        if (c.script.ptr == rm.ptr) try expectEqual(c.code == 2, try p.fileExists("x"));
        if (c.script.ptr == edit.ptr) try expectEqual(c.code == 0, try p.fileExists("new"));
    }
}

test "R3: an unknown mode" {
    const p = try H.Project.init(done);
    defer p.deinit();
    const usage = try p.run(&.{ "ask", "--mode", "nope", "x" }, null);
    try expectEqual(@as(u8, 1), usage.code);
    try expect(contains(usage.stderr, "usage: cx ask"));
    try p.tmp.dir.writeFile(p.io, .{ .sub_path = "home/config.jsonc", .data = "{\"permission_mode\":\"nope\"}" });
    const config = try p.run(&.{ "ask", "x" }, null);
    try expectEqual(@as(u8, 1), config.code);
    try expect(contains(config.stderr, "home/config.jsonc"));
}
```

- [ ] **Step 2: Run them to see them fail.**

Run: `task test && task test:e2e`
Expected: FAIL to compile, among others with `struct 'permissions.permissions' has no member named 'm1Default'` and `struct 'agent.agent' has no member named 'Ask'`.

- [ ] **Step 3: Write the code.**

Patch `src/agent/agent.zig`:

```diff
--- a/src/agent/agent.zig
+++ b/src/agent/agent.zig
@@ -2,6 +2,7 @@
 //! (`prompt.build`), and the interface a UI implements (`surface.Surface`).
 const std = @import("std");
 pub const loop = @import("loop.zig");
+pub const gate = @import("gate.zig");
 pub const prompt = @import("prompt.zig");
 pub const surface = @import("surface.zig");
 
@@ -10,9 +11,12 @@ pub const TurnResult = loop.TurnResult;
 pub const runTurn = loop.runTurn;
 pub const Surface = surface.Surface;
 pub const Decision = surface.Decision;
+pub const Ask = surface.Ask;
+pub const storeErrorText = gate.storeErrorText;
 
 test {
     std.testing.refAllDecls(@This());
+    _ = @import("gate.zig");
     _ = @import("loop.zig");
     _ = @import("prompt.zig");
     _ = @import("surface.zig");
```

Put this at the top of `src/agent/gate.zig`, above the tests:

```zig
//! May a tool call run? Collects what the call touches, lets `permissions` decide, asks the
//! user where that is needed, and remembers what the user wants remembered.
const std = @import("std");
const shared = @import("../shared/shared.zig");
const permissions = @import("../permissions/permissions.zig");
const tools = @import("../tools/tools.zig");
const surface = @import("surface.zig");
const chat = shared.chat;
const Target = permissions.Target;
const Verdict = permissions.decide.Verdict;

pub const denied_by_user_text = "permission denied by user: this call did not run";
pub const denied_noninteractive_text = "permission required: rerun with --yes to approve tools in headless mode, or with another --mode (denied by policy: no one could approve this call, so it did not run)";
pub const denied_danger_text = "permission required: this call is dangerous or touches secret files, which --yes does not approve; only --mode full-access or the user can allow it, so it did not run";
pub const denied_unverified_text = "permission required: a \"deny\" rule may cover this call and cx cannot tell; only the user can allow it, so it did not run";
pub const denied_by_user_rule_text = "permission denied by a rule in the user's config: this call did not run";
pub const out_of_memory_text = "not run: out of memory while checking the permission";
/// Most bytes of a project's pattern shown to the model.
const max_shown_pattern = 200;

/// A call with everything found out about it. All of it lives in the arena given to `judge`,
/// which must live as long as the call runs.
pub const Judged = struct {
    facts: tools.targets.Facts,
    policy: *permissions.decide.Policy,
    verdict: Verdict,

    /// What the tool has to keep to.
    pub fn apply(j: *const Judged, ctx: *tools.Context) void {
        ctx.decided = j.facts.paths;
        ctx.policy = j.policy;
        const unasked = j.verdict.decision == .allow and j.verdict.why == .mode and j.policy.mode == .auto;
        ctx.git_dir = if (unasked) j.facts.git_dir else null;
    }
};

/// `ctx.arena` holds the result. Notices a cancel of the task, so call it with that unblocked.
pub fn judge(state: *permissions.State, ctx: *tools.Context, tool: tools.Tool, call: chat.ToolCall) error{ OutOfMemory, Canceled }!Judged {
    const policy = try ctx.arena.create(permissions.decide.Policy);
    const facts = try tools.targets.collect(ctx, state.places, tool, call);
    // After the facts, which can take a while: the mode may have changed.
    policy.* = try state.policy(ctx.arena);
    return .{ .facts = facts, .policy = policy, .verdict = permissions.decide.decide(policy.*, facts.targets) };
}

pub const Answer = union(enum) {
    run,
    /// The text of the denied result.
    denied: []const u8,
    /// The same, and nobody could be asked.
    nobody: []const u8,
};

/// Asks the user where the verdict says so. `preview`: only for `ask`.
pub fn settle(arena: std.mem.Allocator, state: *permissions.State, s: surface.Surface, yes: bool, j: *const Judged, call: chat.ToolCall, preview: ?tools.Preview) std.mem.Allocator.Error!Answer {
    const v = j.verdict;
    switch (v.decision) {
        .allow => return .run,
        .deny => return .{ .denied = switch (v.why) {
            .project_rule => |r| try projectRuleText(arena, r),
            else => denied_by_user_rule_text,
        } },
        .ask => {},
    }
    if (yes) return switch (v.why) {
        .danger => .{ .nobody = denied_danger_text },
        .unverified => .{ .nobody = denied_unverified_text },
        else => .run,
    };
    const offers = try permissions.suggest.offers(arena, j.policy.*, j.facts.targets, v);
    const answer = s.askPermission(.{
        .call = call,
        .preview = preview,
        .reason = try reasonText(arena, v),
        .session = if (offers.session) |a| try permissions.suggest.text(arena, a) else null,
        .project = if (offers.project) |a| try permissions.suggest.text(arena, a) else null,
    });
    const scope: permissions.Scope = switch (answer) {
        .allow => return .run,
        .deny => return .{ .denied = denied_by_user_text },
        .deny_noninteractive => return .{ .nobody = switch (v.why) {
            .danger => denied_danger_text,
            .unverified => denied_unverified_text,
            else => denied_noninteractive_text,
        } },
        .allow_session => .session,
        .allow_project => .project,
    };
    const approval = (if (scope == .session) offers.session else offers.project) orelse return .{ .denied = denied_by_user_text };
    state.remember(scope, approval) catch |e| s.onNotice(try std.fmt.allocPrint(arena, "not remembered: {s}", .{storeErrorText(e)}));
    return .run;
}

pub fn storeErrorText(e: anyerror) []const u8 {
    return switch (e) {
        error.Corrupt => "permissions.json cannot be read; correct or delete it",
        error.NotRegularFile, error.IsDir => "permissions.json is not a regular file",
        error.TooManyApprovals => "there are too many approvals; remove some with /permissions",
        else => @errorName(e),
    };
}

/// Empty when there is nothing to say but that the mode asks.
fn reasonText(arena: std.mem.Allocator, v: Verdict) std.mem.Allocator.Error![]const u8 {
    return switch (v.why) {
        .danger => |what| if (std.mem.eql(u8, what, "secret file") or std.mem.eql(u8, what, tools.private_state)) what else try std.mem.concat(arena, u8, &.{ "dangerous: ", what }),
        .unverified => "a \"deny\" rule may cover this",
        .user_rule => "your config asks",
        .project_rule => "this project's config asks",
        .outside => "outside the project",
        .guarded => "settings of git or cx",
        .approval, .mode => "",
    };
}

fn projectRuleText(arena: std.mem.Allocator, r: permissions.Rule) std.mem.Allocator.Error![]const u8 {
    const shown = try shared.sanitize.visible(arena, r.pattern orelse "everything");
    const tool = if (r.tool == .any) "*" else @tagName(r.tool);
    return std.fmt.allocPrint(arena, "permission denied by a rule in this project's config (deny {s}: {s}): this call did not run", .{ tool, tools.sanitized(arena, shown, max_shown_pattern) });
}
```

Patch `src/agent/loop.zig`:

```diff
--- a/src/agent/loop.zig
+++ b/src/agent/loop.zig
@@ -2,7 +2,7 @@
 //! failure, or cancellation. Each step streams one model response through the gateway,
 //! persists it, then runs its tool calls through the permission gate:
 //! - consecutive read/meta calls run concurrently in an `std.Io.Group`, each with its own
-//!   arena; any other call first waits for that group and runs alone;
+//!   arena; any other call first waits for that group and runs alone, and so does a question;
 //! - results are persisted in call order, one per call of the assistant message just
 //!   written, so the session log always replays (see `session.replay.load`);
 //! - tools run only after `gw.run` returned `.completed`, so a gateway retry never
@@ -25,14 +25,12 @@ const tools = @import("../tools/tools.zig");
 const session = @import("../session/session.zig");
 const permissions = @import("../permissions/permissions.zig");
 const prompt = @import("prompt.zig");
+const gate = @import("gate.zig");
 const surface = @import("surface.zig");
 const chat = shared.chat;
 
 pub const final_step_note = "This is the final step: tools are disabled. Summarize what you did and what remains.";
 pub const cancelled_text = "cancelled before start";
-pub const denied_by_user_text = "permission denied by user: this call did not run";
-pub const denied_noninteractive_text = "permission required: rerun with --yes to approve tools in headless mode (denied by policy: no one could approve this call, so it did not run)";
-pub const denied_by_policy_text = "permission denied by policy: this call did not run";
 pub const final_step_text = "denied by policy: tools are disabled on the final step (step limit reached), so this call did not run";
 /// Most tool calls run per step; later calls get `too_many_calls_text`.
 pub const max_calls_per_step = 128;
@@ -58,8 +56,9 @@ pub const Turn = struct {
     model_ref: []const u8,
     root: []const u8,
     cwd: []const u8,
-    /// Approve every `ask` without asking (`--yes`).
+    /// Run what would ask, but for dangerous calls (`--yes`).
     yes: bool,
+    permissions: *permissions.State,
     tool_state: *tools.State,
     /// `tools.Context.net`, for `web_fetch`.
     net: *shared.net.Client,
@@ -234,6 +233,8 @@ const Slot = struct {
     /// Set when a call that runs in the group has ended.
     ended: std.Io.Event = .unset,
     in_group: bool = false,
+    /// In `arena`. Null for a tool that cx does not know.
+    judged: ?gate.Judged = null,
 };
 
 /// Decides and runs `calls`, returning one result per call in call order, allocated in
@@ -268,7 +269,9 @@ fn runBatch(t: *Turn, calls: []const chat.ToolCall, result: *TurnResult) ![]chat
         const alone = !concurrentSafe(tool);
         // Also before the question: what it shows may depend on those reads.
         if (alone) drain(t, &group, slots[0..i]);
-        const denied = if (t.cancel.load(.acquire)) null else decide(t, tool, call, result);
+        const judged = if (t.cancel.load(.acquire)) null else judge(t, tool, call, slot);
+        if (judged != null and judged.?.verdict.decision == .ask and !t.yes) drain(t, &group, slots[0..i]);
+        const denied = if (t.cancel.load(.acquire)) null else if (judged) |*j| ask(t, call, slot, j, result) else gate.out_of_memory_text;
         // First, because a cancelled permission prompt answers `deny`.
         if (t.cancel.load(.acquire)) {
             settle(t, call, slot, .cancelled, cancelled_text);
@@ -279,6 +282,7 @@ fn runBatch(t: *Turn, calls: []const chat.ToolCall, result: *TurnResult) ![]chat
             continue;
         }
         try t.surface.onToolStart(call);
+        slot.judged = judged;
         if (alone) {
             runOne(t, call, slot);
             continue;
@@ -332,18 +336,25 @@ fn concurrentSafe(tool: tools.Tool) bool {
     return (tool.effect == .read or tool.effect == .meta) and !std.mem.eql(u8, tool.name, "question");
 }
 
+/// Null when memory ran out, or when `Turn.cancel` is set.
+fn judge(t: *Turn, tool: tools.Tool, call: chat.ToolCall, slot: *Slot) ?gate.Judged {
+    const was = t.io.swapCancelProtection(.unblocked);
+    defer _ = t.io.swapCancelProtection(was);
+    var ctx = context(t, slot.arena.allocator());
+    return gate.judge(t.permissions, &ctx, tool, call) catch |e| {
+        if (e == error.Canceled) t.cancel.store(true, .release);
+        return null;
+    };
+}
+
 /// Null when the call may run, or when `Turn.cancel` is set; otherwise the text of its denied result.
-fn decide(t: *Turn, tool: tools.Tool, call: chat.ToolCall, result: *TurnResult) ?[]const u8 {
-    switch (permissions.m1Default(tool.effect)) {
-        .allow => return null,
-        .deny => return denied_by_policy_text,
-        .ask => {},
-    }
-    if (t.yes) return null;
+fn ask(t: *Turn, call: chat.ToolCall, slot: *Slot, j: *const gate.Judged, result: *TurnResult) ?[]const u8 {
+    // Previews hold whole files: freed as soon as the question is answered.
     var arena = std.heap.ArenaAllocator.init(t.gpa);
     defer arena.deinit();
     var ctx = context(t, arena.allocator());
-    const preview = if (t.surface.wants_previews) tools.preview(&ctx, call) else null;
+    j.apply(&ctx);
+    const preview = if (j.verdict.decision == .ask and !t.yes and t.surface.wants_previews) tools.preview(&ctx, call) else null;
     if (ctx.task_canceled) {
         t.cancel.store(true, .release);
         return null; // the caller looks at the flag first
@@ -351,21 +362,22 @@ fn decide(t: *Turn, tool: tools.Tool, call: chat.ToolCall, result: *TurnResult)
     const answer = answer: {
         const was = t.io.swapCancelProtection(.unblocked);
         defer _ = t.io.swapCancelProtection(was);
-        break :answer t.surface.askPermission(call, preview);
+        break :answer gate.settle(slot.arena.allocator(), t.permissions, t.surface, t.yes, j, call, preview) catch return gate.out_of_memory_text;
     };
-    return switch (answer) {
-        .allow => null,
-        .deny => denied_by_user_text,
-        .deny_noninteractive => blk: {
+    switch (answer) {
+        .run => return null,
+        .denied => |text| return text,
+        .nobody => |text| {
             result.status = .denied_noninteractive;
-            break :blk denied_noninteractive_text;
+            return text;
         },
-    };
+    }
 }
 
 /// Runs one call into `slot`. Never fails: the registry turns every error into a result.
 fn runOne(t: *Turn, call: chat.ToolCall, slot: *Slot) void {
     var ctx = context(t, slot.arena.allocator());
+    if (slot.judged) |*j| j.apply(&ctx);
     const start = nowMs(t.io);
     slot.result = t.registry.execute(&ctx, call);
     if (ctx.task_canceled) t.cancel.store(true, .release);
```

Patch `src/agent/surface.zig`:

```diff
--- a/src/agent/surface.zig
+++ b/src/agent/surface.zig
@@ -9,8 +9,22 @@ const tools = @import("../tools/tools.zig");
 const chat = shared.chat;
 
 /// The user's answer to a permission prompt. `deny_noninteractive` means nobody could be
-/// asked (headless without `--yes`); the turn ends as `denied_noninteractive`.
-pub const Decision = enum { allow, deny, deny_noninteractive };
+/// asked (headless without `--yes`); the turn ends as `denied_noninteractive`. The last two
+/// allow the call and remember `Ask.session` or `Ask.project`, which must not be null then.
+pub const Decision = enum { allow, deny, deny_noninteractive, allow_session, allow_project };
+
+/// A question whether a call may run. Everything is valid during `askPermission` only.
+pub const Ask = struct {
+    /// Model-supplied and untrusted.
+    call: chat.ToolCall,
+    /// The change it would make to files, if that could be worked out.
+    preview: ?tools.Preview = null,
+    /// Why cx asks; empty when only the mode does.
+    reason: []const u8 = "",
+    /// What would be allowed from now on in this session, and in this project. Null: not offered.
+    session: ?[]const u8 = null,
+    project: ?[]const u8 = null,
+};
 
 pub const Surface = struct {
     ctx: *anyopaque,
@@ -26,9 +40,9 @@ pub const Surface = struct {
     onUsageFn: ?*const fn (*anyopaque, record: chat.Usage, context_tokens: u64) void = null,
     /// May wait for the user. When `Turn.cancel` is set, or the wait returns
     /// `error.Canceled` (then it sets `Turn.cancel` itself), it returns `deny`.
-    /// `call` is model-supplied and untrusted. `preview` is the change it would make to files,
-    /// if that could be worked out; both are valid during the call.
-    askPermissionFn: *const fn (*anyopaque, call: chat.ToolCall, preview: ?tools.Preview) Decision,
+    askPermissionFn: *const fn (*anyopaque, Ask) Decision,
+    /// Optional. Something to tell the user that is not for the model. Valid during the call.
+    onNoticeFn: ?*const fn (*anyopaque, text: []const u8) void = null,
     /// False when `askPermission` does not show the preview: then none is worked out, and it
     /// gets null.
     wants_previews: bool = true,
@@ -50,8 +64,11 @@ pub const Surface = struct {
     pub fn onUsage(self: Surface, record: chat.Usage, context_tokens: u64) void {
         if (self.onUsageFn) |f| f(self.ctx, record, context_tokens);
     }
-    pub fn askPermission(self: Surface, call: chat.ToolCall, preview: ?tools.Preview) Decision {
-        return self.askPermissionFn(self.ctx, call, preview);
+    pub fn askPermission(self: Surface, ask: Ask) Decision {
+        return self.askPermissionFn(self.ctx, ask);
+    }
+    pub fn onNotice(self: Surface, text: []const u8) void {
+        if (self.onNoticeFn) |f| f(self.ctx, text);
     }
 };
 
```

Patch `src/agent/test_loop.zig`:

```diff
--- a/src/agent/test_loop.zig
+++ b/src/agent/test_loop.zig
@@ -6,6 +6,7 @@ const config = @import("../config/config.zig");
 const gateway = @import("../gateway/gateway.zig");
 const tools = @import("../tools/tools.zig");
 const session = @import("../session/session.zig");
+const permissions = @import("../permissions/permissions.zig");
 const surface = @import("surface.zig");
 const Turn = @import("loop.zig").Turn;
 const chat = shared.chat;
@@ -34,9 +35,9 @@ pub const RecordingSurface = struct {
     pub fn onToolResult(ctx: *anyopaque, _: chat.ToolResult) anyerror!void {
         of(ctx).tool_results += 1;
     }
-    pub fn ask(ctx: *anyopaque, _: chat.ToolCall, preview: ?tools.Preview) surface.Decision {
+    pub fn ask(ctx: *anyopaque, q: surface.Ask) surface.Decision {
         of(ctx).asks += 1;
-        of(ctx).previews += @intFromBool(preview != null);
+        of(ctx).previews += @intFromBool(q.preview != null);
         return of(ctx).decision;
     }
     pub fn get(self: *RecordingSurface) surface.Surface {
@@ -65,6 +66,7 @@ pub const LoopHarness = struct {
     history: std.ArrayList(chat.Message),
     registry: tools.Registry,
     tool_state: tools.State,
+    permissions: permissions.State,
     cancel: std.atomic.Value(bool),
     surface_state: RecordingSurface,
     yes: bool,
@@ -103,6 +105,7 @@ pub const LoopHarness = struct {
         h.history = .empty;
         h.registry = tools.Registry.init(list);
         h.tool_state = tools.State.init(gpa);
+        h.permissions = .init(gpa, io, .{ .home = home, .places = try tools.targets.places(a, io, &h.env, h.root) });
         h.cancel = std.atomic.Value(bool).init(false);
         h.surface_state = .{};
         h.yes = false;
@@ -113,6 +116,7 @@ pub const LoopHarness = struct {
 
     pub fn deinit(h: *LoopHarness) void {
         if (h.canceller) |*f| f.cancel(h.io);
+        h.permissions.deinit();
         h.tool_state.deinit(h.io);
         h.sess.close();
         h.gw.deinit();
@@ -145,6 +149,7 @@ pub const LoopHarness = struct {
             .cwd = h.root,
             .yes = h.yes,
             .tool_state = &h.tool_state,
+            .permissions = &h.permissions,
             .net = &h.net,
         };
         return &h.t;
```

Patch `src/cli/ask_cmd.zig`:

```diff
--- a/src/cli/ask_cmd.zig
+++ b/src/cli/ask_cmd.zig
@@ -10,7 +10,7 @@ const agent = @import("../agent/agent.zig");
 const runtime = @import("../runtime/runtime.zig");
 const config = @import("../config/config.zig");
 const gateway = @import("../gateway/gateway.zig");
-const tools = @import("../tools/tools.zig");
+const permissions = @import("../permissions/permissions.zig");
 const sinks = @import("sinks.zig");
 const chat = shared.chat;
 
@@ -28,12 +28,13 @@ pub const AskArgs = struct {
     help: bool = false,
     resume_id: ?[]const u8 = null,
     model: ?[]const u8 = null,
+    mode: ?permissions.Mode = null,
     /// Positional words joined with single spaces. Points into a static buffer that
     /// the next `parseAskArgs` call overwrites.
     prompt_words_joined: []const u8 = "",
 };
 
-pub const ParseError = error{ MissingValue, UnknownFlag, PromptTooLong, ConflictingFlags };
+pub const ParseError = error{ MissingValue, UnknownFlag, PromptTooLong, ConflictingFlags, UnknownMode };
 
 var joined_buf: [max_prompt_words_bytes]u8 = undefined;
 
@@ -64,6 +65,10 @@ pub fn parseAskArgs(args: []const []const u8) ParseError!AskArgs {
                 i += 1;
                 if (i == args.len) return error.MissingValue;
                 a.model = args[i];
+            } else if (eql(arg, "--mode")) {
+                i += 1;
+                if (i == args.len) return error.MissingValue;
+                a.mode = permissions.Mode.parse(args[i]) orelse return error.UnknownMode;
             } else return error.UnknownFlag;
             continue;
         }
@@ -144,8 +149,9 @@ pub fn run(init: std.process.Init, args: []const []const u8, out: *std.Io.Writer
 
 fn usageError(err: *std.Io.Writer, e: ParseError) !u8 {
     switch (e) {
-        error.MissingValue => try err.writeAll("cx: --model and --resume need a value\n"),
+        error.MissingValue => try err.writeAll("cx: --model, --mode and --resume need a value\n"),
         error.UnknownFlag => try err.writeAll("cx: unknown flag\n"),
+        error.UnknownMode => try err.writeAll("cx: --mode must be ask, accept-edits, auto or full-access\n"),
         error.PromptTooLong => try err.print("cx: prompt longer than {d} bytes; pipe long input on stdin\n", .{max_prompt_words_bytes}),
         error.ConflictingFlags => try err.writeAll("cx: use --continue or --resume, not both\n"),
     }
@@ -171,6 +177,7 @@ pub fn execute(ctx: Ctx, a: AskArgs, out: *std.Io.Writer, err: *std.Io.Writer) !
         return 1;
     };
     defer rt.deinit();
+    if (a.mode) |m| rt.permissions.setMode(m);
 
     const resumed = a.cont or a.resume_id != null;
     // Model precedence: --model, then (when resuming) the session's recorded model,
@@ -219,6 +226,7 @@ pub fn execute(ctx: Ctx, a: AskArgs, out: *std.Io.Writer, err: *std.Io.Writer) !
         .cwd = rt.cwd,
         .yes = a.yes,
         .tool_state = &rt.tool_state,
+        .permissions = &rt.permissions,
         .net = &rt.net,
     };
 
@@ -338,7 +346,7 @@ pub const Ui = union(enum) {
         }
     }
     /// Headless: nobody can answer. (`--yes` approves before this is asked.)
-    fn askPermission(_: *anyopaque, _: chat.ToolCall, _: ?tools.Preview) agent.Decision {
+    fn askPermission(_: *anyopaque, _: agent.Ask) agent.Decision {
         return .deny_noninteractive;
     }
 };
```

Patch `src/runtime/runtime.zig`:

```diff
--- a/src/runtime/runtime.zig
+++ b/src/runtime/runtime.zig
@@ -11,6 +11,7 @@ const config = @import("../config/config.zig");
 const auth = @import("../auth/auth.zig");
 const gateway = @import("../gateway/gateway.zig");
 const session = @import("../session/session.zig");
+const permissions = @import("../permissions/permissions.zig");
 const tools = @import("../tools/tools.zig");
 pub const conversation = @import("conversation.zig");
 pub const Conversation = conversation.Conversation;
@@ -34,6 +35,9 @@ pub const Runtime = struct {
     gw: gateway.Gateway,
     store: session.Store,
     tool_state: tools.State,
+    /// The mode, rules and approvals. The UI changes them while a turn runs.
+    permissions: permissions.State,
+    permissions_arena: std.heap.ArenaAllocator,
     registry: tools.Registry,
     /// Set to stop the running turn (SIGINT).
     cancel: std.atomic.Value(bool),
@@ -66,6 +70,24 @@ pub const Runtime = struct {
         errdefer gpa.free(root);
         const home = try shared.paths.cxHome(gpa, env);
         errdefer gpa.free(home);
+        var parena = std.heap.ArenaAllocator.init(gpa);
+        errdefer parena.deinit();
+        var state: permissions.State = .init(gpa, io, .{
+            // `config.load` has checked it.
+            .mode = if (loaded.value.permission_mode) |m| permissions.Mode.parse(m) orelse .ask else .ask,
+            .user_rules = loaded.user_rules,
+            .project_rules = loaded.project_rules,
+            .places = try tools.targets.places(parena.allocator(), io, env, root),
+            .home = home,
+        });
+        errdefer state.deinit();
+        state.load() catch |e| switch (e) {
+            error.Canceled, error.OutOfMemory => return e,
+            else => {
+                writeWarning(warn, "the remembered approvals are not used: permissions.json cannot be read; correct or delete it") catch {};
+                warn.flush() catch {};
+            },
+        };
         rt.* = .{
             .gpa = gpa,
             .io = io,
@@ -80,6 +102,8 @@ pub const Runtime = struct {
             .gw = undefined,
             .store = session.Store.init(gpa, io, home),
             .tool_state = tools.State.init(gpa),
+            .permissions = state,
+            .permissions_arena = parena,
             .registry = undefined,
             .cancel = .init(false),
         };
@@ -99,6 +123,8 @@ pub const Runtime = struct {
     pub fn deinit(self: *Runtime) void {
         const gpa = self.gpa;
         self.tool_state.deinit(self.io);
+        self.permissions.deinit();
+        self.permissions_arena.deinit();
         // Before net, creds, cfg and env: orphaned attempts still use them.
         self.gw.deinit();
         self.creds.deinit();
```

Patch `src/tools/registry.zig`:

```diff
--- a/src/tools/registry.zig
+++ b/src/tools/registry.zig
@@ -6,7 +6,6 @@ const builtin = @import("builtin");
 const shared = @import("../shared/shared.zig");
 const config = @import("../config/config.zig");
 const session = @import("../session/session.zig");
-const permissions = @import("../permissions/permissions.zig");
 const tool_mod = @import("tool.zig");
 const meta_tools = @import("meta_tools.zig");
 const chat = shared.chat;
```

Patch `src/ui/app.zig`:

```diff
--- a/src/ui/app.zig
+++ b/src/ui/app.zig
@@ -659,6 +659,7 @@ pub const App = struct {
                 try app.endReply();
                 try app.noteFmt("error: {s}", .{text}, .{ .fg = .red });
             },
+            .notice => |text| try app.note(text, .{ .fg = .yellow }),
             .tool_start => |t| {
                 var arena = std.heap.ArenaAllocator.init(app.gpa);
                 defer arena.deinit();
```

Patch `src/ui/bridge.zig`:

```diff
--- a/src/ui/bridge.zig
+++ b/src/ui/bridge.zig
@@ -9,6 +9,7 @@ const std = @import("std");
 const shared = @import("../shared/shared.zig");
 const agent = @import("../agent/agent.zig");
 const gateway = @import("../gateway/gateway.zig");
+const permissions = @import("../permissions/permissions.zig");
 const tools = @import("../tools/tools.zig");
 const cards = @import("cards.zig");
 const chat = shared.chat;
@@ -43,11 +44,13 @@ pub const What = union(enum) {
     /// The reply starts over.
     retry: gateway.event.Retry,
     failure: []const u8,
+    notice: []const u8,
     tool_start: struct { id: []const u8, name: []const u8, arg: []const u8 },
     tool_end: ToolEnd,
     usage: struct { record: chat.Usage, context_tokens: u64 },
     /// Waits for `answer` with this `seq`.
-    permission: struct { seq: u64, call: chat.ToolCall, preview: ?tools.Preview },
+    /// `reason`, `session` and `project` as in `agent.Ask`.
+    permission: struct { seq: u64, call: chat.ToolCall, preview: ?tools.Preview, reason: []const u8 = "", session: ?[]const u8 = null, project: ?[]const u8 = null },
     question: struct { seq: u64, text: []const u8, options: []const []const u8 },
 };
 
@@ -78,7 +81,8 @@ pub const Outcome = union(enum) {
     err: anyerror,
 };
 
-pub const Answer = union(enum) { allow, deny, text: []const u8 };
+/// `allow_session` and `allow_project` also remember what the request offered.
+pub const Answer = union(enum) { allow, deny, allow_session, allow_project, text: []const u8 };
 
 pub const Wake = struct {
     ctx: *anyopaque,
@@ -135,6 +139,7 @@ pub const Bridge = struct {
             .onToolFinishFn = onToolFinish,
             .onUsageFn = onUsage,
             .askPermissionFn = askPermission,
+            .onNoticeFn = onNotice,
             .asker = .{ .ctx = b, .askFn = askQuestion },
         };
     }
@@ -253,36 +258,51 @@ pub const Bridge = struct {
         b.push(&item) catch item.deinit();
     }
 
-    fn askPermission(ctx: *anyopaque, call: chat.ToolCall, preview: ?tools.Preview) agent.Decision {
+    fn onNotice(ctx: *anyopaque, text: []const u8) void {
+        const b = of(ctx);
+        var item = b.new();
+        item.what = .{ .notice = dupeCut(item.arena.allocator(), text) catch return item.deinit() };
+        b.push(&item) catch item.deinit();
+    }
+
+    fn askPermission(ctx: *anyopaque, q: agent.Ask) agent.Decision {
         const b = of(ctx);
         // A cancel is reported once, and any wait uses it up, even an allocator's lock. Only
         // `wait` lets it through; one that comes later stays for the turn.
         const was = b.io.swapCancelProtection(.blocked);
         defer _ = b.io.swapCancelProtection(was);
         b.forgetAllowed();
-        const a = b.permission(call, preview) catch |e| {
+        const a = b.permission(q) catch |e| {
             // Without memory for the question nobody can allow the call.
             if (e == error.Canceled) b.cancel.store(true, .release);
             return .deny;
         };
-        if (a != .allow) return .deny;
-        if (preview) |p| b.rememberAllowed(call.id, p) catch {};
-        return .allow;
+        const decision: agent.Decision = switch (a) {
+            .allow => .allow,
+            .allow_session => .allow_session,
+            .allow_project => .allow_project,
+            .deny, .text => return .deny,
+        };
+        if (q.preview) |p| b.rememberAllowed(q.call.id, p) catch {};
+        return decision;
     }
 
-    fn permission(b: *Bridge, call: chat.ToolCall, preview: ?tools.Preview) !Answer {
-        try b.pushPermission(call, preview);
+    fn permission(b: *Bridge, q: agent.Ask) !Answer {
+        try b.pushPermission(q);
         return b.wait();
     }
 
-    fn pushPermission(b: *Bridge, call: chat.ToolCall, preview: ?tools.Preview) !void {
+    fn pushPermission(b: *Bridge, q: agent.Ask) !void {
         var item = b.new();
         errdefer item.deinit();
         const a = item.arena.allocator();
         item.what = .{ .permission = .{
             .seq = b.request(.permission),
-            .call = .{ .id = try a.dupe(u8, call.id), .name = try a.dupe(u8, call.name), .args_json = try a.dupe(u8, call.args_json) },
-            .preview = if (preview) |p| copy: {
+            .call = .{ .id = try a.dupe(u8, q.call.id), .name = try a.dupe(u8, q.call.name), .args_json = try a.dupe(u8, q.call.args_json) },
+            .reason = try a.dupe(u8, q.reason),
+            .session = if (q.session) |t| try a.dupe(u8, t) else null,
+            .project = if (q.project) |t| try a.dupe(u8, t) else null,
+            .preview = if (q.preview) |p| copy: {
                 const files = try a.dupe(tools.preview_mod.File, p.files);
                 for (files) |*f| inline for (.{ "path", "to", "real", "real_to", "old", "new" }) |n| {
                     @field(f, n) = try a.dupe(u8, @field(f, n));
```

Patch `src/ui/run.zig`:

```diff
--- a/src/ui/run.zig
+++ b/src/ui/run.zig
@@ -563,6 +563,7 @@ pub const Ui = struct {
             .cwd = rt.cwd,
             .yes = false,
             .tool_state = &rt.tool_state,
+            .permissions = &rt.permissions,
             .net = &rt.net,
         };
         const r = agent.runTurn(&turn, prompt);
```

- [ ] **Step 4: Run the tests.**

Run: `task test && task test:e2e`
Expected: exit 0, with `R6, R8, R23: --yes does not run what is dangerous, refused or unclear` and, end to end, `R1, R3, R23: what runs in cx ask`.

- [ ] **Step 5: Check everything and commit.**

Run: `task ci`
Expected: exit 0.

```bash
git add -A && git status --short
git commit -m "feat(agent): rules, modes and approvals decide what runs" -m "cx ask now refuses to read outside the project and to touch secret files without --yes or --mode full-access."
```

### Task 10: Modes and `/permissions` in the UI

**Implements:** R3 (`cx --mode`), R4, R5, R20, R29 (`/help`, `cx --help`)

**Files:**
- Create: `src/ui/permission_commands.zig`
- Modify: `src/cli/help.zig`, `src/cli/ui_cmd.zig`, `src/ui/app.zig` (`Action`, `App.key`, `App.command`, `App.listKey`), `src/ui/commands.zig`, `src/ui/footer.zig`, `src/ui/run.zig` (`Options`, `Load.run`, `finishLoading`, `perform`, `replaceSession`), `src/ui/ui.zig`
- Test: `src/ui/permission_commands.zig`, `src/ui/app.zig`, `src/ui/footer.zig`, `src/cli/ui_cmd.zig`

**Interfaces:**
- Consumes: `src/permissions/state.zig`: `pub fn getMode(s: *State) types.Mode`; `pub fn setMode(s: *State, mode: types.Mode) void`; `pub fn policy(s: *State, arena: std.mem.Allocator) std.mem.Allocator.Error!decide_mod.Policy`; `pub fn forget(s: *State, scope: Scope, a: Approval) !void`; `pub fn endSession(s: *State) void`; `Mode.next`, `Mode.parse`; `src/permissions/suggest.zig`: `pub fn text(arena: std.mem.Allocator, a: Approval) std.mem.Allocator.Error![]const u8`; `agent.storeErrorText`; `picker.Picker` and `picker.Item`
- Produces:
  - `src/ui/permission_commands.zig`: `pub fn modeItems(arena: std.mem.Allocator, now: Mode) ![]const picker.Item`; `pub const confirm_items = [_]picker.Item`; `pub fn entries(arena: std.mem.Allocator, p: permissions.decide.Policy) ![]const Entry`; `pub fn entryItems(arena: std.mem.Allocator, list: []const Entry) ![]const picker.Item`; `pub fn text(arena: std.mem.Allocator, p: permissions.decide.Policy) ![]const u8`; `pub const Entry = struct { scope: permissions.Scope, approval: Approval };`; `pub const Forget = struct`
  - `src/ui/footer.zig`: `pub fn row(arena: std.mem.Allocator, model: ?[]const u8, mode: ?permissions.Mode, ledger: ?*const runtime.Ledger, width: usize) !Row`
  - `App.mode: ?permissions.Mode` (null while loading), `App.showPermissions(policy)`; actions `set_mode`, `list_permissions`, `forget`
  - `commands.Command`: `mode: ?[]const u8`, `permissions`; `ui.Options.mode: ?permissions.Mode`

**Know this first:**
- `App` has no I/O. It queues actions, and `run.zig` carries them out on `Runtime.permissions`.
- Shift-Tab changes nothing while a prompt, a list or the file completion is open, and never leads to `full-access`.
- Choosing `full-access` in the list opens a second list whose first row is "no". Enter alone does not confirm.
- While loading, the footer has no mode: cx does not know it yet.
- `app.zig` and `run.zig` stay below 1,500 lines (1,442 and 1,456 at the end). Put nothing else into them.

- [ ] **Step 1: Write the failing tests.**

Patch `src/ui/commands.zig`:

```diff
--- a/src/ui/commands.zig
+++ b/src/ui/commands.zig
@@ -541,8 +548,8 @@ test "R27, R29: a session that cannot be opened changes nothing of the open one"
         }
         try t.typed("/resume\r", 0);
         try ui.act();
-        try std.testing.expectEqual(@as(usize, 1), ui.app.list.?.ids.?.len); // not the open one
-        try std.testing.expectEqualStrings(id, ui.app.list.?.ids.?[0]);
+        try std.testing.expectEqual(@as(usize, 1), ui.app.list.?.of.sessions.len); // not the open one
+        try std.testing.expectEqualStrings(id, ui.app.list.?.of.sessions[0]);
         try see(t, "Session");
         try t.typed("\r", 0);
         try ui.act();
```

Patch `src/ui/footer.zig`:

```diff
--- a/src/ui/footer.zig
+++ b/src/ui/footer.zig
@@ -68,11 +75,11 @@ test "R22, R23: the footer" {
     const expect = struct {
         fn f(al: std.mem.Allocator, model: ?[]const u8, ledger: *const runtime.Ledger, want: []const u8) !void {
             var out: std.ArrayList(u8) = .empty;
-            for ((try row(al, model, ledger, 100)).spans) |s| try out.appendSlice(al, s.text);
+            for ((try row(al, model, if (model != null) .ask else null, ledger, 100)).spans) |s| try out.appendSlice(al, s.text);
             try std.testing.expectEqualStrings(want, out.items);
         }
     }.f;
-    try expect(a, null, &l, "loading… · ask · context – · 0 tokens");
+    try expect(a, null, &l, "loading… · context – · 0 tokens");
     try expect(a, "", &l, "no model · ask · context – · 0 tokens");
     try expect(a, "anthropic/claude-sonnet-5-5", &l, "anthropic/claude-sonnet-5-5 · ask · context – · $0.00");
     try l.add("fake/m", .{ .input_tokens = 60_000, .output_tokens = 4_000 }, 64_000);
@@ -83,5 +90,5 @@ test "R22, R23: the footer" {
     try std.testing.expectEqualStrings("$0.0012", try money(a, 1_200_000_000));
     try std.testing.expectEqualStrings("$12.35", try money(a, 12_345_000_000_000));
     try std.testing.expectEqualStrings("4.5M", try tokens(a, 4_540_000));
-    try std.testing.expectEqual(@as(usize, 10), (try row(a, "fake/m", &l, 10)).cols);
+    try std.testing.expectEqual(@as(usize, 10), (try row(a, "fake/m", .full_access, &l, 10)).cols);
 }
```

Create `src/ui/permission_commands.zig` with its tests:

```zig
// ---------------------------------------------------------------- tests

const Harness = @import("test_ui.zig").Harness;
const TestUi = @import("test_ui.zig").TestUi;
const expect = std.testing.expect;

fn modeSet(h: *Harness, want: Mode) !void {
    try std.testing.expectEqual(want, (h.action() orelse return error.NoModeSet).set_mode);
    try std.testing.expectEqual(want, h.app.mode.?);
}

test "R4, R5: Shift-Tab, /mode and the footer" {
    var h = Harness.init();
    defer h.deinit();
    const shift_tab = "\x1b[Z";
    try h.typed(shift_tab);
    try expect(h.action() == null);
    try h.has("loading… · context");
    try h.app.loaded("fake/m", h.now);
    for ([_]Mode{ .accept_edits, .auto, .ask }) |m| {
        try h.typed(shift_tab);
        try modeSet(&h, m);
        try h.has(try std.fmt.allocPrint(h.arena.allocator(), "fake/m · {s} · context", .{m.name()}));
    }
    try h.typed("/mode auto\r");
    try modeSet(&h, .auto);
    try h.typed("/mode nope\r");
    try h.has(unknown_mode_text);
    try h.typed("\x03/mode full-access\r");
    try expect(h.action() == null);
    try h.has("Run everything without asking?");
    try h.typed(shift_tab); // not while a list is open
    try expect(h.action() == null);
    _ = try h.screen();
    try h.typed("\r"); // "no" is the first one
    try expect(h.action() == null and h.app.list == null);
    // The same through the list.
    try h.typed("/mode\r");
    try h.has("also commands that only read (now)");
    for (0..3) |_| try h.typed("\x1b[B");
    _ = try h.screen();
    try h.typed("\r");
    try expect(h.action() == null);
    try h.has("Run everything without asking?");
    try h.typed("\x1b[B");
    _ = try h.screen();
    try h.typed("\r");
    try modeSet(&h, .full_access);
    try h.has("fake/m · full-access · ");
    try h.typed(shift_tab);
    try modeSet(&h, .ask);
    // In a running turn, but not while it asks something.
    try h.typed("go\r");
    try h.sent("go");
    try h.typed(shift_tab);
    try modeSet(&h, .accept_edits);
    try h.event(.{ .permission = .{ .seq = 1, .call = .{ .id = "1", .name = "shell", .args_json = "{\"command\":\"ls\"}" }, .preview = null } });
    try h.has("Allow shell?");
    h.now += 1000;
    try h.typed(shift_tab);
    try expect(h.action() == null);
}

test "R20: /permissions lists everything, and removes an approval" {
    const t = try TestUi.init("{\"text\":\"ok\"}\n");
    defer t.deinit();
    const ui = &t.ui;
    const state = &ui.rt.?.permissions;
    state.user_rules = &.{.{ .tool = .shell, .pattern = "git push *", .action = .deny, .source = "/h/config.jsonc" }};
    state.project_rules = &.{.{ .tool = .any, .action = .deny, .unclear = true, .source = "cx.jsonc" }};
    try state.remember(.session, .edits);
    try state.remember(.project, .{ .command = .{ .words = &.{ "zig", "build" }, .start = true } });
    try t.typed("/permissions\r", 0);
    try ui.act();
    try ui.paint();
    const s = try t.written();
    for ([_][]const u8{
        "mode: ask",
        "all edits in this project",
        "zig build …",
        "deny shell: git push *  (/h/config.jsonc)",
        "*: not understood, so cx asks  (cx.jsonc)",
        "Remove an approval",
    }) |want| expect(std.mem.indexOf(u8, s, want) != null) catch |e| {
        std.debug.print("missing: {s}\n{s}\n", .{ want, s });
        return e;
    };
    try t.typed("\x1b[B", 0);
    try ui.paint();
    try t.typed("\r", 0);
    try ui.act();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const p = try state.policy(arena.allocator());
    try std.testing.expectEqual(@as(usize, 0), p.project_approvals.len);
    try std.testing.expectEqual(@as(usize, 1), p.session_approvals.len);
    // `/clear` ends the session's approvals and keeps the mode.
    state.setMode(.auto);
    try t.typed("/clear\r", 0);
    try ui.act();
    const after = try state.policy(arena.allocator());
    try expect(after.session_approvals.len == 0 and after.mode == .auto);
}
```

Patch `src/ui/ui.zig`:

```diff
--- a/src/ui/ui.zig
+++ b/src/ui/ui.zig
@@ -27,6 +27,7 @@ test {
     _ = @import("view.zig");
     _ = @import("prompt.zig");
     _ = @import("commands.zig");
+    _ = @import("permission_commands.zig");
     _ = @import("app.zig");
     _ = @import("walk.zig");
     _ = @import("run.zig");
```

- [ ] **Step 2: Run them to see them fail.**

Run: `task test`
Expected: FAIL to compile, among others with `src/ui/permission_commands.zig: error: use of undeclared identifier 'Mode'` and `no field named 'of' in struct 'ui.app.App.List'`.

- [ ] **Step 3: Write the code.**

Patch `src/cli/help.zig`:

```diff
--- a/src/cli/help.zig
+++ b/src/cli/help.zig
@@ -7,7 +7,8 @@ pub const text =
     \\cx - a lightweight agentic coding harness
     \\
     \\Usage:
-    \\  cx [-c | -r <id>] [--model <p/m>]   Open the interactive UI
+    \\  cx [-c | -r <id>] [--model <p/m>] [--mode <mode>]
+    \\                                Open the interactive UI
     \\  cx ask [options] "<prompt>"   Run one headless turn
     \\  cx auth login <provider>      Sign in (chatgpt, copilot, google-cloud) or store an API key
     \\  cx auth list                  List stored credentials
@@ -15,17 +16,20 @@ pub const text =
     \\  cx --version                  Print the version
     \\  cx --help                     Print this help
     \\
-    \\ask options (--model, -c and -r also without ask):
+    \\ask options (--model, --mode, -c and -r also without ask):
     \\  --json            Emit NDJSON events
     \\  --model <p/m>     provider/model, e.g. anthropic/claude-sonnet-5-5
-    \\  --yes             Approve every permission prompt for this run
+    \\  --mode <mode>     What runs without asking: ask, accept-edits, auto or full-access
+    \\  --yes             Run what would ask, but nothing dangerous and no secret files
     \\  -c, --continue    Continue the newest session in this project
     \\  -r, --resume <id> Continue the given session
     \\
+    \\In the UI, /mode changes the mode and /permissions lists what is allowed.
+    \\
 ;
 
 test "help names every M1a subcommand" {
-    for ([_][]const u8{ "cx ask", "cx auth login", "cx auth list", "cx auth logout", "--yes", "--json", "--continue", "--resume" }) |needle| {
+    for ([_][]const u8{ "cx ask", "cx auth login", "cx auth list", "cx auth logout", "--yes", "--mode", "/mode", "/permissions", "--json", "--continue", "--resume" }) |needle| {
         try std.testing.expect(std.mem.indexOf(u8, text, needle) != null);
     }
 }
```

Patch `src/cli/ui_cmd.zig`:

```diff
--- a/src/cli/ui_cmd.zig
+++ b/src/cli/ui_cmd.zig
@@ -1,14 +1,16 @@
 //! `cx` without a subcommand: its options and the check for a terminal.
 const std = @import("std");
+const permissions = @import("../permissions/permissions.zig");
 const ui = @import("../ui/ui.zig");
 
 pub const Args = struct {
     cont: bool = false,
     resume_id: ?[]const u8 = null,
     model: ?[]const u8 = null,
+    mode: ?permissions.Mode = null,
 };
 
-pub const ParseError = error{ MissingValue, UnknownOption, ConflictingOptions };
+pub const ParseError = error{ MissingValue, UnknownOption, ConflictingOptions, UnknownMode };
 
 /// `first` and `rest` are the whole command line after `cx`.
 pub fn parse(first: []const u8, rest: []const []const u8) ParseError!Args {
@@ -22,6 +24,8 @@ pub fn parse(first: []const u8, rest: []const []const u8) ParseError!Args {
             a.resume_id = next(rest, &i) orelse return error.MissingValue;
         } else if (is(x, "--model", "--model")) {
             a.model = next(rest, &i) orelse return error.MissingValue;
+        } else if (is(x, "--mode", "--mode")) {
+            a.mode = permissions.Mode.parse(next(rest, &i) orelse return error.MissingValue) orelse return error.UnknownMode;
         } else return error.UnknownOption;
     }
     if (a.cont and a.resume_id != null) return error.ConflictingOptions;
@@ -30,8 +34,9 @@ pub fn parse(first: []const u8, rest: []const []const u8) ParseError!Args {
 
 pub fn errorText(e: ParseError) []const u8 {
     return switch (e) {
-        error.MissingValue => "--model and --resume need a value",
+        error.MissingValue => "--model, --mode and --resume need a value",
         error.UnknownOption => "unknown option. Run cx --help.",
+        error.UnknownMode => "--mode must be ask, accept-edits, auto or full-access",
         error.ConflictingOptions => "use --continue or --resume, not both",
     };
 }
@@ -62,6 +67,7 @@ pub fn run(init: std.process.Init, a: Args) !u8 {
         .cont = a.cont,
         .resume_id = a.resume_id,
         .model = a.model,
+        .mode = a.mode,
     }, &err.interface);
 }
 
```

Patch `src/ui/app.zig`:

```diff
--- a/src/ui/app.zig
+++ b/src/ui/app.zig
@@ -4,6 +4,7 @@
 const std = @import("std");
 const shared = @import("../shared/shared.zig");
 const gateway = @import("../gateway/gateway.zig");
+const permissions = @import("../permissions/permissions.zig");
 const runtime = @import("../runtime/runtime.zig");
 const session = @import("../session/session.zig");
 const bridge = @import("bridge.zig");
@@ -13,6 +14,7 @@ const editor_mod = @import("editor.zig");
 const footer = @import("footer.zig");
 const keys = @import("keys.zig");
 const markdown = @import("markdown.zig");
+const permission_commands = @import("permission_commands.zig");
 const picker = @import("picker.zig");
 const prompt_mod = @import("prompt.zig");
 const style = @import("style.zig");
@@ -59,12 +61,18 @@ pub const Action = union(enum) {
     list_sessions,
     /// Open this one instead of the current one. Owned.
     open_session: []u8,
+    set_mode: permissions.Mode,
+    /// Pass the permissions to `App.showPermissions`.
+    list_permissions,
+    /// Remove this approval. Owned.
+    forget: permission_commands.Forget,
 
     fn deinit(a: Action, gpa: std.mem.Allocator) void {
         switch (a) {
             .send, .read_output, .open_session => |t| gpa.free(t),
             .answer => |x| if (x.answer == .text) gpa.free(x.answer.text),
-            .cancel, .quit, .abandon, .clear, .list_sessions => {},
+            .forget => |f| f.deinit(),
+            .cancel, .quit, .abandon, .clear, .list_sessions, .set_mode, .list_permissions => {},
         }
     }
 };
@@ -144,6 +152,8 @@ pub const App = struct {
 
     /// Null while loading; owned.
     model: ?[]u8 = null,
+    /// Null while loading.
+    mode: ?permissions.Mode = null,
     /// The open session's; borrowed.
     ledger: ?*runtime.Ledger = null,
 
@@ -157,8 +167,8 @@ pub const App = struct {
     };
     const List = struct {
         picker: picker.Picker,
-        /// Of the sessions, in the order of the items; null for models.
-        ids: ?[]const []const u8,
+        /// Lists in the order of the items.
+        of: union(enum) { models, sessions: []const []const u8, modes, full_access, approvals: []const permission_commands.Entry },
         /// The user has seen the row that is chosen now.
         seen: bool = false,
     };
@@ -233,6 +243,10 @@ pub const App = struct {
         // It takes back an answer that is not given yet, whatever the composer shows by now.
         if (k.code == .esc and app.hasAnswer()) return app.stop(now);
         if (try app.completeKey(k)) return;
+        if (k.code == .tab and k.shift and !k.ctrl and !k.alt) {
+            if (app.mode) |m| if (!app.complete.isOpen()) try app.setMode(m.next());
+            return;
+        }
         if (k.code == .esc) return app.stop(now);
         if (k.isCtrl('c')) return app.interrupt(now);
         if (k.isCtrl('o')) return app.showOutput(now);
@@ -410,6 +424,7 @@ pub const App = struct {
                 if (app.phase == .loading) return app.say("cx is still loading", now);
                 if (app.phase == .running) return app.say(turn_runs_text, now);
             },
+            .mode, .permissions => if (app.phase == .loading) return app.say("cx is still loading", now),
             .cost, .help, .quit => {},
         }
         var arena = std.heap.ArenaAllocator.init(app.gpa);
@@ -423,8 +438,15 @@ pub const App = struct {
                 try app.setModel(n);
             } else {
                 const p = try picker.Picker.init(app.gpa, "Model", try commands.modelItems(a));
-                app.list = .{ .picker = p, .ids = null };
+                app.list = .{ .picker = p, .of = .models };
             },
+            .mode => |name| if (name) |n| {
+                const m = permissions.Mode.parse(n) orelse return app.say(permission_commands.unknown_mode_text, now);
+                try app.chooseMode(m);
+            } else {
+                app.list = .{ .picker = try .init(app.gpa, "Mode", try permission_commands.modeItems(a, app.mode.?)), .of = .modes };
+            },
+            .permissions => try app.actions.append(app.gpa, .list_permissions),
             .clear => try app.actions.append(app.gpa, .clear),
             .@"resume" => try app.actions.append(app.gpa, .list_sessions),
             .cost => try app.note(try commands.costText(a, app.ledger), .{}),
@@ -443,6 +465,35 @@ pub const App = struct {
         try app.noteFmt("model: {s}", .{name}, faint);
     }
 
+    /// `full_access` only after a second question.
+    fn chooseMode(app: *App, m: permissions.Mode) !void {
+        if (m != .full_access or app.mode.? == .full_access) return app.setMode(m);
+        const p = try picker.Picker.init(app.gpa, "Run everything without asking?", &permission_commands.confirm_items);
+        app.closeList();
+        app.list = .{ .picker = p, .of = .full_access };
+    }
+
+    fn setMode(app: *App, m: permissions.Mode) !void {
+        try app.actions.append(app.gpa, .{ .set_mode = m });
+        app.mode = m;
+    }
+
+    /// What `/permissions` shows; the approvals also as a list to remove one.
+    pub fn showPermissions(app: *App, p: permissions.decide.Policy) !void {
+        var arena = std.heap.ArenaAllocator.init(app.gpa);
+        defer arena.deinit();
+        const a = arena.allocator();
+        try app.note(try permission_commands.text(a, p), .{});
+        const list = try permission_commands.entries(a, p);
+        if (list.len == 0) return;
+        var pick = try picker.Picker.init(app.gpa, "Remove an approval (Esc keeps all)", try permission_commands.entryItems(a, list));
+        errdefer pick.deinit();
+        const own = try pick.arena.allocator().alloc(permission_commands.Entry, list.len);
+        for (own, list) |*to, e| to.* = .{ .scope = e.scope, .approval = try e.approval.dupe(pick.arena.allocator()) };
+        app.closeList();
+        app.list = .{ .picker = pick, .of = .{ .approvals = own } };
+    }
+
     /// Opens the list of `/resume`. `now_ms` is wall clock time.
     pub fn chooseSession(app: *App, list: []const session.Summary, now_ms: i64, now: i64) !void {
         // A message that came right behind the command has started a turn, which uses the session.
@@ -455,7 +506,7 @@ pub const App = struct {
         const ids = try p.arena.allocator().alloc([]const u8, list.len);
         for (ids, list) |*id, s| id.* = try p.arena.allocator().dupe(u8, s.id);
         app.closeList(); // `/model` can have come right behind as well
-        app.list = .{ .picker = p, .ids = ids };
+        app.list = .{ .picker = p, .of = .{ .sessions = ids } };
     }
 
     /// Enter and Tab take only a row that the user has seen as the chosen one.
@@ -468,11 +519,28 @@ pub const App = struct {
             .ignored => {},
             .closed => app.closeList(),
             .chosen => |i| {
+                // Choosing a mode may open another list in its place.
+                if (l.of == .modes) {
+                    const m: permissions.Mode = @fromBackingInt(@intCast(i));
+                    app.closeList();
+                    return app.chooseMode(m);
+                }
                 defer app.closeList();
-                const ids = l.ids orelse return app.setModel(l.picker.items[i].label);
-                const own = try app.gpa.dupe(u8, ids[i]);
-                errdefer app.gpa.free(own);
-                try app.actions.append(app.gpa, .{ .open_session = own });
+                switch (l.of) {
+                    .modes => unreachable,
+                    .models => try app.setModel(l.picker.items[i].label),
+                    .full_access => if (i == 1) try app.setMode(.full_access),
+                    .sessions => |ids| {
+                        const own = try app.gpa.dupe(u8, ids[i]);
+                        errdefer app.gpa.free(own);
+                        try app.actions.append(app.gpa, .{ .open_session = own });
+                    },
+                    .approvals => |list| {
+                        const f = try permission_commands.Forget.init(app.gpa, list[i]);
+                        errdefer f.deinit();
+                        try app.actions.append(app.gpa, .{ .forget = f });
+                    },
+                }
             },
         }
     }
@@ -552,6 +620,7 @@ pub const App = struct {
     /// cx has loaded; `model` is empty when none is set.
     pub fn loaded(app: *App, model: []const u8, now: i64) !void {
         app.model = try app.gpa.dupe(u8, model);
+        app.mode = app.mode orelse .ask;
         app.phase = .idle;
         if (app.queued == null) return;
         if (model.len == 0) {
@@ -844,20 +913,20 @@ pub const App = struct {
             try rows.append(arena, if (notice) |text|
                 try picker.cut(arena, &.{.{ .text = text, .style = .{ .fg = .yellow } }}, w)
             else
-                try footer.row(arena, app.model, app.ledger, w));
+                try footer.row(arena, app.model, app.mode, app.ledger, w));
             return .{ .finished = app.finished.items, .rows = rows.items, .cursor = at, .prompt = true };
         }
         if (app.list) |*l| {
             try rows.appendSlice(arena, try l.picker.rows(arena, w, h.list));
             app.shows_list = h.list > 1; // the first one is the title
-            if (h.footer > 0) try rows.append(arena, try footer.row(arena, app.model, app.ledger, w));
+            if (h.footer > 0) try rows.append(arena, try footer.row(arena, app.model, app.mode, app.ledger, w));
             return .{ .finished = app.finished.items, .rows = rows.items, .cursor = null };
         }
         const shown = if (h.composer < composer.rows.len) try app.editor.view(arena, w, h.composer) else composer;
         const cursor: Cursor = .{ .row = rows.items.len + shown.cursor.row, .col = shown.cursor.col };
         try rows.appendSlice(arena, shown.rows);
         if (h.list > 0) try rows.appendSlice(arena, try app.complete.rows(arena, w, h.list));
-        if (h.footer > 0) try rows.append(arena, try footer.row(arena, app.model, app.ledger, w));
+        if (h.footer > 0) try rows.append(arena, try footer.row(arena, app.model, app.mode, app.ledger, w));
         return .{ .finished = app.finished.items, .rows = rows.items, .cursor = cursor };
     }
 
```

Patch `src/ui/commands.zig`:

```diff
--- a/src/ui/commands.zig
+++ b/src/ui/commands.zig
@@ -17,6 +17,9 @@ pub const Command = union(enum) {
     cost,
     help,
     quit,
+    /// The mode named after it; null opens the list.
+    mode: ?[]const u8,
+    permissions,
     /// Looks like a command and is none.
     unknown,
 };
@@ -31,8 +34,9 @@ pub fn parse(text: []const u8) ?Command {
     const arg = words.next();
     if (words.next() != null) return .unknown;
     if (std.mem.eql(u8, name, "model")) return .{ .model = arg };
+    if (std.mem.eql(u8, name, "mode")) return .{ .mode = arg };
     if (arg != null) return .unknown;
-    inline for (.{ "clear", "resume", "cost", "help", "quit" }) |n| if (std.mem.eql(u8, name, n)) return @field(Command, n);
+    inline for (.{ "clear", "resume", "cost", "help", "quit", "permissions" }) |n| if (std.mem.eql(u8, name, n)) return @field(Command, n);
     return .unknown;
 }
 
@@ -43,6 +47,8 @@ pub fn message(text: []const u8) []const u8 {
 
 pub const help_text =
     \\/model [provider/model]  choose the model for the next turns
+    \\/mode [mode]             choose what runs without asking: ask, accept-edits, auto, full-access
+    \\/permissions             show rules and remembered approvals, and remove an approval
     \\/clear                   start a new session
     \\/resume                  go on with another session of this project
     \\/cost                    tokens and estimated cost of this session
@@ -52,6 +58,7 @@ pub const help_text =
     \\Enter sends. Alt-Enter, Shift-Enter or Ctrl-J starts a new line.
     \\@ completes the names of project files.
     \\Up and Down at the first and last line bring back earlier messages.
+    \\Shift-Tab goes to the next mode.
     \\Esc, Ctrl-C: stop the turn. Esc closes a list. Ctrl-C clears text; twice quits.
     \\Ctrl-D quits when there is no text and no turn runs.
     \\Ctrl-O prints the whole output of the last tool, or all of a permission prompt.
```

Patch `src/ui/footer.zig`:

```diff
--- a/src/ui/footer.zig
+++ b/src/ui/footer.zig
@@ -1,6 +1,7 @@
 //! The last row: model, mode, context use and cost. Also how tokens and money are written.
 const std = @import("std");
 const gateway = @import("../gateway/gateway.zig");
+const permissions = @import("../permissions/permissions.zig");
 const runtime = @import("../runtime/runtime.zig");
 const picker = @import("picker.zig");
 const style = @import("style.zig");
@@ -9,8 +10,8 @@ const Span = style.Span;
 
 const faint: style.Style = .{ .fg = .gray };
 
-/// `model` is empty while there is none, null while cx still loads.
-pub fn row(arena: std.mem.Allocator, model: ?[]const u8, ledger: ?*const runtime.Ledger, width: usize) !Row {
+/// `model` is empty while there is none. It and `mode` are null while cx still loads.
+pub fn row(arena: std.mem.Allocator, model: ?[]const u8, mode: ?permissions.Mode, ledger: ?*const runtime.Ledger, width: usize) !Row {
     const name = if (model) |m| (if (m.len > 0) m else "no model") else "loading…";
     const used = if (ledger) |l| l.context_tokens else null;
     const context = if (used != null and model != null and model.?.len > 0)
@@ -19,7 +20,13 @@ pub fn row(arena: std.mem.Allocator, model: ?[]const u8, ledger: ?*const runtime
         "context –";
     return picker.cut(arena, &.{
         .{ .text = try picker.oneLine(arena, name), .style = .{ .fg = .cyan } },
-        .{ .text = " · ask · ", .style = faint },
+        .{ .text = " · ", .style = faint },
+        .{ .text = if (mode) |m| m.name() else "", .style = switch (mode orelse .ask) {
+            .ask => faint,
+            .accept_edits, .auto => .{ .fg = .yellow },
+            .full_access => .{ .fg = .red, .bold = true },
+        } },
+        .{ .text = if (mode != null) " · " else "", .style = faint },
         .{ .text = context, .style = faint },
         .{ .text = " · ", .style = faint },
         .{ .text = try cost(arena, model orelse "", ledger), .style = faint },
```

Put this at the top of `src/ui/permission_commands.zig`, above the tests:

```zig
//! `/mode` and `/permissions`: what their lists and texts say.
const std = @import("std");
const permissions = @import("../permissions/permissions.zig");
const picker = @import("picker.zig");
const written = @import("written.zig");
const Approval = permissions.Approval;
const Mode = permissions.Mode;

pub const unknown_mode_text = "the modes are ask, accept-edits, auto and full-access";

/// One approval that can be removed.
pub const Entry = struct { scope: permissions.Scope, approval: Approval };

/// An entry with all its memory.
pub const Forget = struct {
    arena: std.heap.ArenaAllocator,
    entry: Entry,

    pub fn init(gpa: std.mem.Allocator, e: Entry) !Forget {
        var arena = std.heap.ArenaAllocator.init(gpa);
        errdefer arena.deinit();
        const own = try e.approval.dupe(arena.allocator());
        return .{ .arena = arena, .entry = .{ .scope = e.scope, .approval = own } };
    }
    pub fn deinit(f: Forget) void {
        f.arena.deinit();
    }
};

/// In the order of `Mode`.
pub fn modeItems(arena: std.mem.Allocator, now: Mode) ![]const picker.Item {
    const out = try arena.alloc(picker.Item, Mode.names.len);
    for (out, 0..) |*o, i| {
        const m: Mode = @fromBackingInt(@intCast(i));
        const what = switch (m) {
            .ask => "asks before edits, commands and web pages",
            .accept_edits => "edits in the project run",
            .auto => "also commands that only read",
            .full_access => "everything runs, also what is dangerous",
        };
        o.* = .{ .label = m.name(), .detail = if (m == now) try std.mem.concat(arena, u8, &.{ what, " (now)" }) else what };
    }
    return out;
}

/// The first one changes nothing.
pub const confirm_items = [_]picker.Item{
    .{ .label = "no, go back" },
    .{ .label = "yes, full-access", .detail = "commands, edits and web pages run without a question, anywhere" },
};

pub fn entries(arena: std.mem.Allocator, p: permissions.decide.Policy) ![]const Entry {
    var out: std.ArrayList(Entry) = .empty;
    for (p.session_approvals) |a| try out.append(arena, .{ .scope = .session, .approval = a });
    for (p.project_approvals) |a| try out.append(arena, .{ .scope = .project, .approval = a });
    return out.items;
}

pub fn entryItems(arena: std.mem.Allocator, list: []const Entry) ![]const picker.Item {
    const out = try arena.alloc(picker.Item, list.len);
    for (list, out) |e, *o| o.* = .{
        .label = try written.text(arena, try permissions.suggest.text(arena, e.approval)),
        .detail = if (e.scope == .session) "this session" else "this project",
    };
    return out;
}

/// The mode, the approvals and the rules with their files.
pub fn text(arena: std.mem.Allocator, p: permissions.decide.Policy) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.print(arena, "mode: {s}", .{p.mode.name()});
    for ([_][]const Approval{ p.session_approvals, p.project_approvals }, [_][]const u8{ "allowed in this session", "allowed in this project" }) |list, title| {
        try out.print(arena, "\n{s}:{s}", .{ title, if (list.len == 0) " nothing" else "" });
        for (list) |a| try out.print(arena, "\n  {s}", .{try written.text(arena, try permissions.suggest.text(arena, a))});
    }
    for ([_][]const permissions.Rule{ p.user_rules, p.project_rules }, [_][]const u8{ "rules of your config", "rules of this project's config" }) |list, title| {
        try out.print(arena, "\n{s}:{s}", .{ title, if (list.len == 0) " none" else "" });
        for (list) |r| {
            const tool = if (r.tool == .any) "*" else @tagName(r.tool);
            if (r.unclear) {
                try out.print(arena, "\n  {s}: not understood, so cx asks", .{tool});
            } else try out.print(arena, "\n  {t} {s}: {s}", .{ r.action, tool, if (r.pattern) |x| try written.text(arena, x) else "everything" });
            if (r.source.len > 0) try out.print(arena, "  ({s})", .{try written.text(arena, r.source)});
        }
    }
    return out.items;
}
```

Patch `src/ui/run.zig`:

```diff
--- a/src/ui/run.zig
+++ b/src/ui/run.zig
@@ -5,11 +5,13 @@ const builtin = @import("builtin");
 const shared = @import("../shared/shared.zig");
 const config = @import("../config/config.zig");
 const agent = @import("../agent/agent.zig");
+const permissions = @import("../permissions/permissions.zig");
 const runtime = @import("../runtime/runtime.zig");
 const session = @import("../session/session.zig");
 const app_mod = @import("app.zig");
 const bridge = @import("bridge.zig");
 const keys = @import("keys.zig");
+const permission_commands = @import("permission_commands.zig");
 const picker = @import("picker.zig");
 const App = app_mod.App;
 const Bridge = bridge.Bridge;
@@ -33,6 +35,7 @@ pub const Options = struct {
     cont: bool = false,
     resume_id: ?[]const u8 = null,
     model: ?[]const u8 = null,
+    mode: ?permissions.Mode = null,
     in: std.posix.fd_t = 0,
     out: std.posix.fd_t = 1,
     /// `err` is a terminal, so as good as always the one of `out`. Messages then go to `out`,
@@ -105,6 +108,7 @@ pub const Load = struct {
             return;
         };
         l.rt = rt;
+        if (o.mode) |m| rt.permissions.setMode(m);
         l.warnings = warn.written();
         var diag: runtime.conversation.Diag = .{};
         const choice: ?runtime.Conversation.Choice = if (o.cont) .newest else if (o.resume_id) |id| .{ .id = id } else null;
@@ -333,6 +337,7 @@ pub const Ui = struct {
         var lines = std.mem.tokenizeScalar(u8, l.warnings, '\n');
         while (lines.next()) |line| try ui.app.note(line, .{ .fg = .yellow });
         if (ui.conv) |c| try ui.app.resumed(c);
+        ui.app.mode = l.rt.?.permissions.getMode();
         try ui.app.loaded(l.model, ui.now());
         ui.startWalk();
     }
@@ -441,6 +446,26 @@ pub const Ui = struct {
                 defer ui.o.gpa.free(id);
                 if (ui.turn == null) try ui.openSession(id);
             },
+            .set_mode => |m| ui.rt.?.permissions.setMode(m),
+            .list_permissions => {
+                var arena = std.heap.ArenaAllocator.init(ui.o.gpa);
+                defer arena.deinit();
+                try ui.app.showPermissions(try ui.rt.?.permissions.policy(arena.allocator()));
+            },
+            .forget => |f| {
+                defer f.deinit();
+                try ui.forget(f);
+            },
+        }
+    }
+
+    fn forget(ui: *Ui, f: permission_commands.Forget) !void {
+        var buf: [200]u8 = undefined;
+        if (ui.rt.?.permissions.forget(f.entry.scope, f.entry.approval)) |_| {
+            try ui.app.note("removed; cx asks again", .{ .fg = .gray });
+        } else |e| {
+            if (e == error.Canceled) return e;
+            try ui.app.note(std.fmt.bufPrint(&buf, "not removed: {s}", .{agent.storeErrorText(e)}) catch "not removed", .{ .fg = .red });
         }
     }
 
@@ -448,6 +473,7 @@ pub const Ui = struct {
     fn replaceSession(ui: *Ui, next: ?*runtime.Conversation) !void {
         const jobs = ui.rt.?.tool_state.resetSession(ui.o.io); // they write into its folder
         if (ui.conv) |c| c.close();
+        ui.rt.?.permissions.endSession();
         ui.conv = next;
         try ui.app.sessionClosed(jobs);
     }
```

- [ ] **Step 4: Run the tests.**

Run: `task test`
Expected: exit 0, with `R4, R5: Shift-Tab, /mode and the footer` and `R20: /permissions lists everything, and removes an approval`.

- [ ] **Step 5: Check everything and commit.**

Run: `task ci`
Expected: exit 0.

```bash
git add -A && git status --short
git commit -m "feat(ui): modes in the footer, Shift-Tab, /mode and /permissions"
```

### Task 11: The two-step prompt

**Implements:** R14, R15 to R18 and R20 end to end, R2 and R5 in the terminal

**Files:**
- Modify: `src/ui/app.zig` (`promptKey`), `src/ui/commands.zig`, `src/ui/prompt.zig`, `tests/e2e/permissions.zig`, `tests/e2e/ui.zig`
- Test: `src/ui/prompt.zig`, `src/ui/app.zig`, `tests/e2e/permissions.zig`, `tests/e2e/ui.zig` (the wording `y once · n no`)

**Interfaces:**
- Consumes: from Task 9 the item `permission` with `reason`, `session` and `project`, and `bridge.Answer.allow_session` and `allow_project`
- Produces:
  - `src/ui/prompt.zig`: `pub const Outcome = union(enum)`; `pub fn goTo(p: *Prompt, step: Step) void`; `pub fn meant(p: *const Prompt, k: keys.Key) ?u8`; `pub fn answerHeight(p: *const Prompt, arena: std.mem.Allocator, width: usize) !usize`; `pub fn answer(p: *const Prompt, arena: std.mem.Allocator, width: usize, height: usize) !struct { rows: []const Row, cursor: ?Cursor }`
  - `Prompt.step`: `ask`, `session` or `project`
  - `tests/e2e/ui.zig`: `open`, `idle`, `quit`, `quiet` and `settle` are public

**Know this first:**
- `a` and `p` follow the rules for `y`: 300 ms on the screen, one second without typing, enough of the call visible. The key that opened the second step is no typing, so its `y` needs the 300 ms only.
- What will be remembered is shown in full or cannot be confirmed. Below 25 columns the prompt says `too small · n no` instead of wrapping its keys.
- In the second step `n` and Esc go back. They do not deny the call or stop the turn.
- In end-to-end tests wait with `ui.quiet()` before every answer, also after one that led to the next question.

- [ ] **Step 1: Write the failing tests.**

Patch `src/ui/app.zig`:

```diff
--- a/src/ui/app.zig
+++ b/src/ui/app.zig
@@ -1215,7 +1226,7 @@ test "R14, R15, R25: early input goes to the draft, and the answer comes later"
     const call: shared.chat.ToolCall = .{ .id = "1", .name = "shell", .args_json = "{\"command\":\"rm \\u001b[8mx\"}" };
     try h.event(.{ .permission = .{ .seq = 9, .call = call, .preview = null } });
     try h.typed("y\r"); // before it is painted
-    try h.has("Allow shell?\n  rm \\x1b[8mx\ny allow");
+    try h.has("Allow shell?\n  rm \\x1b[8mx\ny once");
     h.now += 299;
     try h.typed("y\r");
     try std.testing.expectEqual(null, h.action());
@@ -1288,7 +1299,7 @@ test "R14, R15: a prompt that went off the screen cannot be answered" {
     try h.typed("y");
     try std.testing.expectEqual(null, h.action());
     h.app.size = .{ .cols = 20, .rows = 6 };
-    try h.has("Allow shell?\n  l\n60 more lines, Ctrl\nwindow too small · ");
+    try h.has("Allow shell?\n  l\n60 more lines, Ctrl\ntoo small · n no\n");
     h.now += 1000;
     try h.typed("\x0f"); // Ctrl-O
     _ = try h.screen();
@@ -1297,7 +1308,7 @@ test "R14, R15: a prompt that went off the screen cannot be answered" {
     try h.typed("y");
     try std.testing.expectEqual(null, h.action());
     h.app.size = .{ .cols = 20, .rows = 7 };
-    try h.has("Allow shell?\n  l\n  l\n59 more lines, Ctrl\ny allow");
+    try h.has("Allow shell?\n  l\n  l\n59 more lines, Ctrl\ny once");
     h.now += 299;
     try h.typed("y");
     try std.testing.expectEqual(null, h.action());
```

Patch `src/ui/commands.zig`:

```diff
--- a/src/ui/commands.zig
+++ b/src/ui/commands.zig
@@ -309,7 +309,7 @@ test "R27: the chosen row stays on the screen in any window, and a prompt comes
     // No turn runs while a list is open. If one did, its prompt could not be hidden.
     h.app.phase = .running;
     try h.event(.{ .permission = .{ .seq = 1, .call = .{ .id = "1", .name = "shell", .args_json = "{\"command\":\"ls\"}" }, .preview = null } });
-    try h.has("Allow shell?\n  ls\ny allow");
+    try h.has("Allow shell?\n  ls\ny once");
     h.now += 2000;
     try h.typed("y");
     try expect(h.action().?.answer.answer == .allow);
```

Patch `src/ui/prompt.zig`:

```diff
--- a/src/ui/prompt.zig
+++ b/src/ui/prompt.zig
@@ -321,7 +390,7 @@ test "R14: allowing takes the title, two rows of the effect and the count of the
         _ = try p.shown(a, 40, height);
         _ = p.seen(0);
         try std.testing.expect(!p.takes(y, 10_000, true) and p.takes(n, 10_000, true));
-        try std.testing.expect(std.mem.startsWith(u8, try lines(a, (try p.answer(a, 40, 1)).rows), "window too small · n deny"));
+        try std.testing.expect(std.mem.startsWith(u8, try lines(a, (try p.answer(a, 40, 1)).rows), "window too small · n no"));
     }
     try std.testing.expectEqualStrings("Allow shell?\n  a\n  b\n2 more lines, Ctrl-O shows all\n", try lines(a, try p.shown(a, 40, 4)));
     try std.testing.expect(p.seen(20_000) and !p.seen(20_100));
@@ -458,7 +527,7 @@ test "R15: a prompt right after another one waits anew, also for a key that is h
     try std.testing.expectEqual(@as(u64, 1), h.action().?.answer.seq);
     try std.testing.expect(h.app.prompt == null);
     try h.event(try permission(2, "two", a));
-    try h.has("  two\ny allow");
+    try h.has("  two\ny once");
     // It repeats for longer than the prompt waits.
     for (0..20) |_| {
         h.now += 90;
@@ -586,7 +655,7 @@ test "R14, R19: the prompt and the card say what a move overwrites and that only
     defer h.deinit();
     const a = h.arena.allocator();
     try h.event(.{ .permission = .{ .seq = 1, .call = .{ .id = "1", .name = "apply_patch", .args_json = "{\"patch\":\"P\"}" }, .preview = .{ .files = &files } } });
-    try h.has("Allow apply_patch?\nmove a to b (replaces the file that is there)\n  1 - 1\n  1 + 2\ndelete l (only the link; /x/real stays)\ny allow");
+    try h.has("Allow apply_patch?\nmove a to b (replaces the file that is there)\n  1 - 1\n  1 + 2\ndelete l (only the link; /x/real stays)\ny once");
     h.now += 300;
     try h.typed("y");
     try std.testing.expect(h.action().?.answer.answer == .allow);
@@ -680,7 +749,7 @@ test "R15: the key that answered one prompt does not answer the next while it is
         try h.has(if (k[0] == 'y') "y went to the draft · wait a second, press it again" else "n went to the draft · wait a second, press it again");
         for ([_]u16{ 6, 20 }) |rows| {
             h.app.size = .{ .cols = 40, .rows = rows };
-            try h.has("Allow shell?\n  two\ny allow");
+            try h.has("Allow shell?\n  two\ny once");
         }
         h.now += 1000;
         try h.typed(k);
@@ -695,10 +764,10 @@ test "R15: the notice about an early y does not make a small window take no answ
     defer h.deinit();
     h.app.size = .{ .cols = 40, .rows = 7 };
     try h.event(try permission(1, "a\\nb\\nc\\nd", h.arena.allocator()));
-    try h.has("Allow shell?\n  a\n  b\n2 more lines, Ctrl-O shows all\ny allow");
+    try h.has("Allow shell?\n  a\n  b\n2 more lines, Ctrl-O shows all\ny once");
     h.now += 299;
     try h.typed("y");
-    try h.has("2 more lines, Ctrl-O shows all\ny allow · n deny · Esc stop the turn\ny went to the draft");
+    try h.has("2 more lines, Ctrl-O shows all\ny once · n no\ny went to the draft");
     h.now += 1000;
     _ = try h.screen();
     try h.typed("y");
@@ -753,3 +822,87 @@ test "R11, R15: Esc right behind an answer stops the turn also when the draft ha
     try std.testing.expectEqual(null, h.action());
     try std.testing.expect(!h.app.complete.isOpen());
 }
+
+fn offered(seq: u64) bridge.What {
+    return .{ .permission = .{ .seq = seq, .call = .{ .id = "1", .name = "shell", .args_json = "{\"command\":\"zig build test -Dx\"}" }, .preview = null, .session = "zig build test …", .project = "zig build test …" } };
+}
+
+test "R14: what will be remembered is shown before it is, and only its y allows the call" {
+    var h = try running();
+    defer h.deinit();
+    try h.event(offered(1));
+    try h.has("Allow shell?\n  zig build test -Dx\ny once · a this session · p this project · n no\n");
+    h.now += 300;
+    try h.typed("p");
+    try std.testing.expectEqual(null, h.action());
+    try h.has("Allow from now on in this project?\n  zig build test …\ny remember and run · n back\n");
+    // It is another question, so it waits as well; but `p` was no typing.
+    h.now += 299;
+    try h.typed("\r");
+    h.now += 299;
+    try h.typed("\r");
+    h.now += 300;
+    try h.typed("n");
+    try std.testing.expectEqual(null, h.action());
+    try h.has("Allow shell?");
+    // `n` was typing: whoever types "any" allows nothing.
+    h.now += 300;
+    try h.typed("y");
+    try std.testing.expectEqual(null, h.action());
+    h.now += 1000;
+    try h.typed("a");
+    try h.has("in this session?\n  zig build test …\ny remember");
+    try h.typed("\x1b");
+    try h.has("Allow shell?");
+    try std.testing.expectEqual(null, h.action());
+    h.now += 1000;
+    try h.typed("p");
+    _ = try h.screen();
+    h.now += 300;
+    try h.typed("y");
+    try std.testing.expect(h.action().?.answer.answer == .allow_project);
+    // Ctrl-C stops the turn in the second step too.
+    try h.event(offered(2));
+    _ = try h.screen();
+    h.now += 1000;
+    try h.typed("a");
+    _ = try h.screen();
+    try h.typed("\x03");
+    try std.testing.expect(h.action().? == .cancel);
+}
+
+test "R14: without an offer its key is missing, and a reason comes before the call" {
+    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
+    defer arena.deinit();
+    const a = arena.allocator();
+    var p = madeCall("shell", "{\"command\":\"rm -rf x\"}");
+    defer p.deinit();
+    p.ask.permission.reason = "dangerous: rm -rf\x1b";
+    try std.testing.expectEqualStrings("Allow shell?\ndangerous: rm -rf\\x1b\n  rm -rf x\n", try lines(a, try p.shown(a, 40, 10)));
+    try std.testing.expectEqualStrings("y once · n no\n", try lines(a, (try p.answer(a, 40, 5)).rows));
+    for ("ap") |c| try std.testing.expect(try p.key(.{ .code = .{ .char = c } }) == .nothing);
+    // The reason is needed to allow it.
+    _ = try p.shown(a, 40, 2);
+    try std.testing.expect(!p.legible);
+}
+
+test "R14: what is remembered has to be on the screen in full, and narrow windows keep the keys" {
+    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
+    defer arena.deinit();
+    const a = arena.allocator();
+    var p = madeCall("shell", "{\"command\":\"x\"}");
+    defer p.deinit();
+    p.ask.permission.session = "x '" ++ shared.text.repeat("w", 60) ++ "'";
+    _ = try p.shown(a, 19, 10);
+    try std.testing.expectEqual(@as(usize, 2), try p.answerHeight(a, 19));
+    try std.testing.expect(std.mem.endsWith(u8, try lines(a, (try p.answer(a, 19, 5)).rows), "n no\n"));
+    try std.testing.expect(try p.key(.{ .code = .{ .char = 'a' } }) == .step);
+    const all = (try p.rowsFor(19)).len;
+    for ([_]usize{ all - 1, all }) |height| {
+        _ = try p.shown(a, 19, height);
+        _ = p.seen(0);
+        try std.testing.expectEqual(height == all, p.takes(.{ .code = .{ .char = 'y' } }, 1000, true));
+        const keys_rows = try lines(a, (try p.answer(a, 19, 5)).rows);
+        try std.testing.expectEqual(height < all, std.mem.eql(u8, keys_rows, "too small · n back\n"));
+    }
+}
```

Patch `tests/e2e/permissions.zig`:

```diff
--- a/tests/e2e/permissions.zig
+++ b/tests/e2e/permissions.zig
@@ -1,6 +1,8 @@
 //! Modes, rules and remembered approvals, through `cx ask` and the interactive UI.
 const std = @import("std");
 const H = @import("harness.zig");
+const ui = @import("ui.zig");
+const term = @import("term.zig");
 
 const expect = std.testing.expect;
 const expectEqual = std.testing.expectEqual;
@@ -64,3 +66,134 @@ test "R3: an unknown mode" {
     try expectEqual(@as(u8, 1), config.code);
     try expect(contains(config.stderr, "home/config.jsonc"));
 }
+
+test "R4, R5: the mode changes in a running turn, and /clear keeps it" {
+    const p = try H.Project.init(call("write", "{\"path\":\"a\",\"content\":\"x\"}") ++ call("write", "{\"path\":\"b\",\"content\":\"x\"}") ++ done);
+    defer p.deinit();
+    const t = try ui.open(p, &.{});
+    defer t.deinit();
+    try t.send("go\r");
+    try t.see("Allow write?");
+    try t.send("\x1b[Z"); // not while it asks
+    try ui.quiet();
+    try t.send("a");
+    try t.see("all edits in this project");
+    try ui.quiet();
+    try t.send("y");
+    try t.see("Finished.");
+    try ui.settle(); // Enter does nothing right after an answer
+    try expect(try p.fileExists("a") and try p.fileExists("b"));
+    for ([_][]const u8{ "accept-edits", "auto", "ask", "accept-edits" }) |mode| {
+        try t.send("\x1b[Z");
+        try t.see(try std.fmt.allocPrint(p.arena.allocator(), "fake/m · {s} · ", .{mode}));
+    }
+    try t.send("/clear\r");
+    try t.see("new session");
+    try t.see("fake/m · accept-edits · ");
+    try ui.quit(t);
+}
+
+test "R14, R18, R20: a project's approval is stored after its own y, holds for later sessions, and can be removed" {
+    const touch = call("shell", "{\"command\":\"touch made\"}");
+    const p = try H.Project.init(touch ++ done ++ touch ++ done ++ touch ++ done ++ touch ++ done);
+    defer p.deinit();
+    const a = p.arena.allocator();
+    const store = try std.fs.path.join(a, &.{ p.home, "permissions.json" });
+    {
+        const t = try ui.open(p, &.{});
+        defer t.deinit();
+        try t.send("go\r");
+        try t.see("y once · a this session · p this project · n no");
+        try ui.quiet();
+        try t.send("p");
+        try t.see("Allow from now on in this project?");
+        try t.see("touch …");
+        try ui.quiet();
+        try t.send("n");
+        try t.see("Allow shell?");
+        try ui.quiet();
+        try t.send("n");
+        try t.see("Finished.");
+        try expect(!try p.fileExists("made"));
+        try std.testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(p.io, store, .{}));
+        try ui.idle(t);
+        try ui.quiet();
+        try t.send("again\r");
+        try t.see("Allow shell?");
+        try ui.quiet();
+        try t.send("p");
+        try t.see("y remember and run · n back");
+        try ui.quiet();
+        try t.send("y");
+        try t.see("✓ shell  touch made");
+        try ui.idle(t);
+        try ui.quit(t);
+    }
+    // Another process and session.
+    const next = try p.run(&.{ "ask", "x" }, null);
+    try expectEqual(@as(u8, 0), next.code);
+    const t = try ui.open(p, &.{});
+    defer t.deinit();
+    try t.send("/permissions\r");
+    try t.see("Remove an approval");
+    try t.send("\r");
+    try t.see("removed; cx asks again");
+    try t.send("go\r");
+    try t.see("Allow shell?");
+    try t.send("\x1b");
+    try t.gone("Allow shell?");
+    try ui.quit(t);
+}
+
+test "R2, R16: all edits of the session, but not those that change what git does" {
+    const p = try H.Project.init(call("write", "{\"path\":\"one.txt\",\"content\":\"1\\n\"}") ++
+        call("write", "{\"path\":\"sub/two.txt\",\"content\":\"2\\n\"}") ++
+        call("write", "{\"path\":\".git/info/attributes\",\"content\":\"3\\n\"}") ++ done);
+    defer p.deinit();
+    const t = try ui.open(p, &.{});
+    defer t.deinit();
+    try t.send("go\r");
+    try t.see("y once · a this session · n no"); // `p` is not offered for an edit
+    try ui.quiet();
+    try t.send("a");
+    try t.see("Allow from now on in this session?");
+    try t.see("all edits in this project");
+    try ui.quiet();
+    try t.send("y");
+    // The second file needs no answer, the third does.
+    try t.see("attributes");
+    try t.see("y once · n no");
+    try expect(try p.fileExists("one.txt") and try p.fileExists("sub/two.txt"));
+    try ui.quiet();
+    try t.send("n");
+    try t.see("Finished.");
+    try expect(!try p.fileExists(".git/info/attributes"));
+    try ui.quit(t);
+}
+
+test "R18: two processes that store at once keep both approvals" {
+    const p = try H.Project.init("");
+    defer p.deinit();
+    const a = p.arena.allocator();
+    var terms: [2]*term.Term = undefined;
+    for (&terms, [_][]const u8{ "one", "two" }) |*t, name| {
+        const script = try std.fmt.allocPrint(a, "{{\"tool_calls\":[{{\"name\":\"shell\",\"args\":{{\"command\":\"mkfifo {s}\"}}}}]}}\n{s}", .{ name, done });
+        const file = try std.fmt.allocPrint(a, "script-{s}.jsonl", .{name});
+        try p.tmp.dir.writeFile(p.io, .{ .sub_path = file, .data = script });
+        try p.env.put("CX_FAKE_SCRIPT", try std.fs.path.join(a, &.{ p.base, file }));
+        try p.env.put("CX_FAKE_STATE", try std.fmt.allocPrint(a, "{s}/state-{s}", .{ p.base, name }));
+        t.* = try ui.open(p, &.{});
+        try t.*.send("go\r");
+        try t.*.see("Allow shell?");
+    }
+    defer for (terms) |t| t.deinit();
+    try ui.quiet();
+    for (terms) |t| try t.send("p");
+    for (terms) |t| try t.see("y remember and run");
+    try ui.quiet();
+    for (terms) |t| try t.send("y");
+    for (terms) |t| try t.see("Finished.");
+    const bytes = try p.tmp.dir.readFileAlloc(p.io, "home/permissions.json", a, .limited(1 << 20));
+    try expect(contains(bytes, "\"one\"") and contains(bytes, "\"two\""));
+    for (terms) |t| try ui.quit(t);
+}
```

Patch `tests/e2e/ui.zig`:

```diff
--- a/tests/e2e/ui.zig
+++ b/tests/e2e/ui.zig
@@ -16,7 +16,7 @@ fn contains(hay: []const u8, needle: []const u8) bool {
 }
 
 /// Starts cx and waits until it can run turns.
-fn open(p: *H.Project, args: []const []const u8) !*Term {
+pub fn open(p: *H.Project, args: []const []const u8) !*Term {
     const t = try Term.start(p, args);
     errdefer t.deinit();
     try t.see(ready);
@@ -24,12 +24,12 @@ fn open(p: *H.Project, args: []const []const u8) !*Term {
 }
 
 /// Until no turn runs: every turn shows what it does, or asks.
-fn idle(t: *Term) !void {
+pub fn idle(t: *Term) !void {
     try t.gone("• ");
 }
 
 /// Ctrl-D, and the terminal is as it was.
-fn quit(t: *Term) !void {
+pub fn quit(t: *Term) !void {
     try idle(t);
     try t.send("\x04");
     try std.testing.expectEqual(@as(u8, 0), try t.exit());
@@ -450,12 +450,12 @@ test "R28: going on with a session shows its last exchange" {
 }
 
 /// Waits until `y` and `n` answer again: long enough after the last key for a new one.
-fn quiet() !void {
+pub fn quiet() !void {
     try io.sleep(.fromMilliseconds(1100), .awake);
 }
 
 /// Waits out the time in which a new prompt takes no answer, or Enter does nothing after one.
-fn settle() !void {
+pub fn settle() !void {
     try io.sleep(.fromMilliseconds(350), .awake);
 }
 
@@ -756,13 +756,13 @@ test "R14, R15: a window that is too small for the call takes no y until it has
     defer t.deinit();
     try t.see(ready);
     try t.send("go\r");
-    try t.see("window too small · n deny");
+    try t.see("window too small · n no");
     try quiet();
     try t.send("y");
     try quiet();
     try expect(!try p.fileExists("made"));
     try t.resize(60, 24);
-    try t.see("y allow · n deny");
+    try t.see("y once · n no");
     try quiet();
     try t.send("y");
     try t.see("Finished.");
```

- [ ] **Step 2: Run them to see them fail.**

Run: `task test && task test:e2e`
Expected: FAIL to compile, among others with `no field named 'reason' in struct` and `no field named 'session' in struct`.

- [ ] **Step 3: Write the code.**

Patch `src/ui/app.zig`:

```diff
--- a/src/ui/app.zig
+++ b/src/ui/app.zig
@@ -279,18 +279,27 @@ pub const App = struct {
     /// after any other.
     fn promptKey(app: *App, k: keys.Key, t: i64, quiet: bool, now: i64) !void {
         const p = &app.prompt.?;
+        if (k.code == .esc and p.step != .ask) return p.goTo(.ask);
         if (k.code == .esc or k.isCtrl('c')) return app.stop(now);
         if (!p.takes(k, t, quiet)) {
             p.early_at = now;
             if (!prompt_mod.isPrintable(k)) return;
-            if (p.meant(k)) |answer| {
-                const text = if (answer == .allow) "y went to the draft · wait a second, press it again" else "n went to the draft · wait a second, press it again";
+            if (p.meant(k)) |c| {
+                const text = switch (c) {
+                    inline 'y', 'n', 'a', 'p' => |x| [_]u8{x} ++ " went to the draft · wait a second, press it again",
+                    else => unreachable,
+                };
                 app.notice = .{ .text = text, .until = now + notice_ms, .early = true };
             }
             return app.edited(try app.editor.key(k), now); // that it does not fit matters more
         }
         const answer: bridge.Answer = switch (try p.key(k)) {
             .nothing => return,
+            // What it asks now is read before it is answered, so this key was no typing.
+            .step => {
+                if (p.step != .ask) app.text_at = t - prompt_mod.quiet_ms;
+                return;
+            },
             .too_long => return app.say(too_long_text, now),
             .show_all => {
                 if (app.printing) return;
@@ -300,6 +309,8 @@ pub const App = struct {
             },
             .allow => .allow,
             .deny => .deny,
+            .allow_session => .allow_session,
+            .allow_project => .allow_project,
             .text => |text| .{ .text = try shared.sanitize.strip(app.gpa, text) },
         };
         errdefer if (answer == .text) app.gpa.free(answer.text);
```

Patch `src/ui/prompt.zig`:

```diff
--- a/src/ui/prompt.zig
+++ b/src/ui/prompt.zig
@@ -36,6 +36,10 @@ pub const Outcome = union(enum) {
     nothing,
     allow,
     deny,
+    allow_session,
+    allow_project,
+    /// Another step: what is asked has changed.
+    step,
     /// Valid until the prompt is freed.
     text: []const u8,
     /// Print all of it.
@@ -48,9 +52,11 @@ pub const Prompt = struct {
     arena: std.heap.ArenaAllocator,
     seq: u64,
     ask: union(enum) {
-        permission: struct { call: shared.chat.ToolCall, preview: ?tools.Preview },
+        permission: struct { call: shared.chat.ToolCall, preview: ?tools.Preview, reason: []const u8, session: ?[]const u8, project: ?[]const u8 },
         question: struct { text: []const u8, options: []const []const u8 },
     },
+    /// Of a permission: the question, or what `a` or `p` would remember.
+    step: Step = .ask,
     /// When it was first seen on the terminal; null while it is not there.
     shown_at: ?i64 = null,
     /// The last frame has enough of the call to allow it, and since when the terminal shows that.
@@ -66,7 +72,9 @@ pub const Prompt = struct {
     laid_rows: []const Row = &.{},
     /// Its first rows that say what is asked, and what of the effect could not be laid out.
     laid_top: usize = 0,
-    laid_for: struct { width: usize = 0, selected: ?usize = null } = .{},
+    laid_for: struct { width: usize = 0, selected: ?usize = null, step: Step = .ask } = .{},
+
+    const Step = enum { ask, session, project };
 
     /// Takes the memory of `item`, which is a permission or a question. `item` stays valid to free.
     pub fn init(gpa: std.mem.Allocator, item: *bridge.Item) Prompt {
@@ -79,7 +87,7 @@ pub const Prompt = struct {
                 else => unreachable,
             },
             .ask = switch (item.what) {
-                .permission => |p| .{ .permission = .{ .call = p.call, .preview = p.preview } },
+                .permission => |p| .{ .permission = .{ .call = p.call, .preview = p.preview, .reason = p.reason, .session = p.session, .project = p.project } },
                 .question => |q| .{ .question = .{ .text = q.text, .options = q.options } },
                 else => unreachable,
             },
@@ -122,21 +130,53 @@ pub const Prompt = struct {
         if (p.ask == .question or !isPrintable(k)) return true;
         if (!quiet) return false;
         if (isChar(k, 'n')) return true;
-        return isChar(k, 'y') and if (p.legible_at) |since| t - since >= guard_ms else false;
+        return p.allows(k) != null and if (p.legible_at) |since| t - since >= guard_ms else false;
     }
 
     /// What `k` would answer to the permission on the screen, if it came at a better time.
-    pub fn meant(p: *const Prompt, k: keys.Key) ?enum { allow, deny } {
+    pub fn meant(p: *const Prompt, k: keys.Key) ?u8 {
         if (p.ask != .permission or p.shown_at == null) return null;
-        if (isChar(k, 'n')) return .deny;
-        return if (isChar(k, 'y') and p.legible) .allow else null;
+        if (isChar(k, 'n')) return 'n';
+        return if (p.legible) p.allows(k) else null;
+    }
+
+    /// `k` when it is one of the keys on the way to allow the call.
+    fn allows(p: *const Prompt, k: keys.Key) ?u8 {
+        const x = &p.ask.permission;
+        if (isChar(k, 'y')) return 'y';
+        if (p.step != .ask) return null;
+        if (isChar(k, 'a') and x.session != null) return 'a';
+        return if (isChar(k, 'p') and x.project != null) 'p' else null;
+    }
+
+    /// Asks something else from now on, which the user has to see first.
+    pub fn goTo(p: *Prompt, step: Step) void {
+        p.step = step;
+        p.legible = false;
+        p.hidden();
     }
 
     /// A key that may answer, see `takes`. Esc and Ctrl-C are the caller's.
     pub fn key(p: *Prompt, k: keys.Key) !Outcome {
         if (k.isCtrl('o')) return .show_all;
         const q = switch (p.ask) {
-            .permission => return if (isChar(k, 'y')) .allow else if (isChar(k, 'n')) .deny else .nothing,
+            .permission => {
+                if (isChar(k, 'n')) {
+                    if (p.step == .ask) return .deny;
+                    p.goTo(.ask);
+                    return .step;
+                }
+                switch (p.allows(k) orelse return .nothing) {
+                    'y' => return switch (p.step) {
+                        .ask => .allow,
+                        .session => .allow_session,
+                        .project => .allow_project,
+                    },
+                    'a' => p.goTo(.session),
+                    else => p.goTo(.project),
+                }
+                return .step;
+            },
             .question => |q| q,
         };
         const typed = std.mem.trim(u8, p.editor.text.items, &std.ascii.whitespace);
@@ -176,6 +216,19 @@ pub const Prompt = struct {
         var rows: std.ArrayList(Row) = .empty;
         switch (p.ask) {
             .permission => |x| {
+                if (p.step != .ask) {
+                    const what = if (p.step == .session) x.session.? else x.project.?;
+                    try rows.appendSlice(arena, try wrap_mod.wrap(arena, &.{
+                        .{ .text = if (p.step == .session) "Allow from now on in this session?" else "Allow from now on in this project?", .style = .{ .fg = .yellow } },
+                    }, .{ .width = width }));
+                    try rows.appendSlice(arena, try wrap_mod.wrap(arena, &.{.{ .text = try written.text(arena, what), .style = .{ .bold = true } }}, .{
+                        .width = width,
+                        .first = &.{.{ .text = "  " }},
+                        .rest = &.{.{ .text = "  " }},
+                        .mode = .exact,
+                    }));
+                    return .{ .rows = rows.items, .top = rows.items.len };
+                }
                 // In full, and written out: it can be the model's text. So can the effect, which
                 // `cards` has written out already.
                 try rows.appendSlice(arena, try wrap_mod.wrap(arena, &.{
@@ -183,6 +236,7 @@ pub const Prompt = struct {
                     .{ .text = try written.name(arena, x.call.name), .style = .{ .fg = .yellow, .bold = true } },
                     .{ .text = "?", .style = .{ .fg = .yellow } },
                 }, .{ .width = width, .rest = &.{.{ .text = "  " }}, .mode = .exact }));
+                if (x.reason.len > 0) try rows.appendSlice(arena, try wrap_mod.wrap(arena, &.{.{ .text = try written.text(arena, x.reason), .style = .{ .fg = .red } }}, .{ .width = width }));
                 const effect = try cards.effect(arena, x.call, x.preview, width);
                 const top = rows.items.len + cards.noteRows(effect);
                 try rows.appendSlice(arena, effect);
@@ -210,13 +264,13 @@ pub const Prompt = struct {
 
     /// The laid out body. Valid until the next call.
     pub fn rowsFor(p: *Prompt, width: usize) ![]const Row {
-        if (p.laid_rows.len == 0 or p.laid_for.width != width or p.laid_for.selected != p.selected) {
+        if (p.laid_rows.len == 0 or p.laid_for.width != width or p.laid_for.selected != p.selected or p.laid_for.step != p.step) {
             p.laid_rows = &.{};
             _ = p.laid.reset(.retain_capacity);
             const l = try p.lay(p.laid.allocator(), width);
             p.laid_rows = l.rows;
             p.laid_top = l.top;
-            p.laid_for = .{ .width = width, .selected = p.selected };
+            p.laid_for = .{ .width = width, .selected = p.selected, .step = p.step };
         }
         return p.laid_rows;
     }
@@ -225,7 +279,8 @@ pub const Prompt = struct {
     /// Decides whether that is enough to allow the call.
     pub fn shown(p: *Prompt, arena: std.mem.Allocator, width: usize, height: usize) ![]const Row {
         const all = try p.rowsFor(width);
-        p.legible = all.len <= height or height >= p.laid_top + min_effect_rows + 1;
+        // What is remembered has to be there in full.
+        p.legible = all.len <= height or p.step == .ask and height >= p.laid_top + min_effect_rows + 1;
         if (!p.legible) p.legible_at = null;
         if (all.len <= height or height == 0) return all[0..@min(all.len, height)];
         const missing = try std.fmt.allocPrint(arena, "{d} more lines, Ctrl-O shows all", .{all.len - (height - 1)});
@@ -234,23 +289,37 @@ pub const Prompt = struct {
     }
 
     pub fn answerHeight(p: *const Prompt, arena: std.mem.Allocator, width: usize) !usize {
-        return if (p.ask == .permission) 1 else (try p.editor.view(arena, width, max_answer_rows)).rows.len + 1;
+        return if (p.ask == .permission) (try p.keysRows(arena, width, true)).len else (try p.editor.view(arena, width, max_answer_rows)).rows.len + 1;
+    }
+
+    /// The keys of a permission. One row when not `legible`: what is legible then must not
+    /// depend on it.
+    fn keysRows(p: *const Prompt, arena: std.mem.Allocator, width: usize, legible: bool) ![]const Row {
+        const x = &p.ask.permission;
+        var out: std.ArrayList(Span) = .empty;
+        const add = struct {
+            fn f(a: std.mem.Allocator, to: *std.ArrayList(Span), k: []const u8, what: []const u8) !void {
+                try to.appendSlice(a, &.{ .{ .text = k, .style = .{ .bold = true } }, .{ .text = what, .style = faint } });
+            }
+        }.f;
+        if (!legible) {
+            try out.appendSlice(arena, &.{ .{ .text = if (width < 25) "too small" else "window too small", .style = .{ .fg = .yellow } }, .{ .text = " · ", .style = faint } });
+        } else if (p.step != .ask) {
+            try add(arena, &out, "y", " remember and run · ");
+        } else {
+            try add(arena, &out, "y", " once · ");
+            if (x.session != null) try add(arena, &out, "a", " this session · ");
+            if (x.project != null) try add(arena, &out, "p", " this project · ");
+        }
+        try add(arena, &out, "n", if (p.step == .ask) " no" else " back");
+        return wrap_mod.wrap(arena, out.items, .{ .width = width });
     }
 
     /// How to answer, in `height` rows, at least 1. Null: no cursor. After `shown`.
     pub fn answer(p: *const Prompt, arena: std.mem.Allocator, width: usize, height: usize) !struct { rows: []const Row, cursor: ?Cursor } {
         if (p.ask == .permission) {
-            const allow: []const Span = if (p.legible)
-                &.{ .{ .text = "y", .style = .{ .bold = true } }, .{ .text = " allow · ", .style = faint } }
-            else
-                &.{ .{ .text = "window too small", .style = .{ .fg = .yellow } }, .{ .text = " · ", .style = faint } };
-            const row = try picker.cut(arena, try std.mem.concat(arena, Span, &.{ allow, &.{
-                .{ .text = "n", .style = .{ .bold = true } },
-                .{ .text = " deny · ", .style = faint },
-                .{ .text = "Esc", .style = .{ .bold = true } },
-                .{ .text = " stop the turn", .style = faint },
-            } }), width);
-            return .{ .rows = try arena.dupe(Row, &.{row}), .cursor = null };
+            const rows = try p.keysRows(arena, width, p.legible);
+            return .{ .rows = rows[0..@min(rows.len, height)], .cursor = null };
         }
         const v = try p.editor.view(arena, width, @max(height, 2) - 1);
         if (height < 2) return .{ .rows = v.rows, .cursor = v.cursor };
```

- [ ] **Step 4: Run the tests.**

Run: `task test && task test:e2e`
Expected: exit 0, with `R14: what will be remembered is shown before it is, and only its y allows the call` and, end to end, `R14, R18, R20: a project's approval is stored after its own y, holds for later sessions, and can be removed`, `R2, R16: all edits of the session, but not those that change what git does` and `R18: two processes that store at once keep both approvals`.

- [ ] **Step 5: Check everything and commit.**

Run: `task ci`
Expected: exit 0.

```bash
git add -A && git status --short
git commit -m "feat(ui): allow calls like this one for the session or the project"
```

### Task 12: Documentation and the main spec

**Implements:** R29

**Files:**
- Create: `docs/permissions.md`
- Modify: `README.md`, `docs/orchestration/specs/2026-12-11-cx-architecture-design.md`, `docs/ui.md`, `src/cli/help.zig`
- Test: `src/cli/help.zig`

**Interfaces:**
- Consumes: `permissions.Mode.names`, `permissions.read_only.programs`, `src/permissions/danger.zig`: `pub const secret = struct`
- Produces:
  - `docs/permissions.md`, linked from `docs/ui.md` and `README.md`

**Know this first:**
- The test compares the guide with the tables in the code. Whoever adds a program or a secret name later has to document it.
- The main spec keeps its requirement numbers. R22 to R24, R31 and R41 point to this milestone's spec.

- [ ] **Step 1: Write the failing tests.**

Patch `src/cli/help.zig`:

```diff
--- a/src/cli/help.zig
+++ b/src/cli/help.zig
@@ -49,3 +49,36 @@ test "the --model example is in the built-in model table" {
     }
     return error.ExampleModelNotInTable;
 }
+
+test "R29: the documentation names the modes, programs, secret files and commands" {
+    const permissions = @import("../permissions/permissions.zig");
+    const gpa = std.testing.allocator;
+    const read = struct {
+        fn f(path: []const u8) ![]const u8 {
+            return std.Io.Dir.cwd().readFileAlloc(std.testing.io, path, std.testing.allocator, .limited(1 << 20));
+        }
+    }.f;
+    const doc = try read("docs/permissions.md");
+    defer gpa.free(doc);
+    const has = struct {
+        fn f(hay: []const u8, word: []const u8) !void {
+            var buf: [64]u8 = undefined;
+            if (std.mem.indexOf(u8, hay, try std.fmt.bufPrint(&buf, "`{s}`", .{word})) != null) return;
+            std.debug.print("docs/permissions.md does not name {s}\n", .{word});
+            return error.NotDocumented;
+        }
+    }.f;
+    for (permissions.Mode.names) |m| try has(doc, m);
+    for (permissions.read_only.programs) |p| try has(doc, p.name);
+    for ([_][]const u8{ "status", "diff", "show", "log", "rev-parse", "branch" }) |g| try has(doc, g);
+    const secret = permissions.danger.secret;
+    for (secret.names ++ secret.examples) |n| try has(doc, n);
+    inline for (secret.endings) |n| try has(doc, "*" ++ n);
+    inline for (secret.keys) |n| try has(doc, n ++ "*");
+    inline for (secret.in_home) |n| try has(doc, "~/" ++ n);
+    for ([_][]const u8{ "docs/ui.md", "README.md" }) |path| {
+        const text_ = try read(path);
+        defer gpa.free(text_);
+        try std.testing.expect(std.mem.indexOf(u8, text_, "permissions.md)") != null);
+    }
+}
```

- [ ] **Step 2: Run them to see them fail.**

Run: `task test`
Expected: FAIL: `error: 'cli.help.test.R29: the documentation names the modes, programs, secret files and commands' failed:`, because `docs/permissions.md` does not exist.

- [ ] **Step 3: Write the code.**

Patch `README.md`:

````diff
--- a/README.md
+++ b/README.md
@@ -48,7 +48,7 @@ Or run one turn without it:
 cx ask --model anthropic/claude-sonnet-5-5 "explain src/main.zig"
 ```
 
-`--yes` approves every permission prompt, and `--json` writes the events to stdout as NDJSON:
+`--yes` runs what would ask, but nothing dangerous and no secret files, and `--json` writes the events to stdout as NDJSON:
 
 ```sh
 cx ask --yes --model anthropic/claude-sonnet-5-5 "fix the failing test"
@@ -67,9 +67,11 @@ Piped stdin is appended to the prompt:
 git diff | cx ask --model anthropic/claude-haiku-5-5 "review this diff"
 ```
 
-Without `--yes`, `cx ask` denies a tool call that needs permission, because nobody can answer the prompt. Exit codes: `0` done, `2` a tool was denied for want of `--yes`, `1` anything else.
+Without `--yes`, `cx ask` denies a tool call that needs permission, because nobody can answer the prompt. Exit codes: `0` done, `2` a tool was denied because nobody could allow it, `1` anything else.
 
-Set a default model in `~/.cx/config.jsonc` (`{"model": "anthropic/claude-sonnet-5-5"}`) to drop `--model`. Project config goes in `cx.jsonc` or `.cx/config.jsonc`. It cannot set credentials, provider endpoints or Google Cloud projects, or `full-access` mode.
+`--mode` chooses what runs without asking: `ask`, `accept-edits`, `auto` or `full-access`. [docs/permissions.md](docs/permissions.md) explains the modes, rules and approvals.
+
+Set a default model in `~/.cx/config.jsonc` (`{"model": "anthropic/claude-sonnet-5-5"}`) to drop `--model`. Project config goes in `cx.jsonc` or `.cx/config.jsonc`. It cannot set credentials, provider endpoints, Google Cloud projects or the permission mode, and cannot allow anything.
 
 ## Privacy
 
````

Patch `docs/orchestration/specs/2026-12-11-cx-architecture-design.md`:

```diff
--- a/docs/orchestration/specs/2026-12-11-cx-architecture-design.md
+++ b/docs/orchestration/specs/2026-12-11-cx-architecture-design.md
@@ -130,12 +130,9 @@ This is the umbrella architecture spec. Each milestone (M1–M4, see Design §11
 - R21. `glob` and `grep` run in-process (no subprocess) and respect `.gitignore`.
 
 **Permissions, hooks, skills, compaction (M2)**
-- R22. Permission rules are `{tool, pattern, action}`. They are evaluated in one pass over a single ordered list made of these layers, lowest to highest: mode rules, agent rules, config rules, session grants, danger rules. The last matching rule wins, and no match means `ask`.
-  - Modes are `ask`, `accept-edits`, `auto`, and `full-access`. Mode switching (`/mode`, shift-tab, `--mode`) also arrives in M2.
-  - Mode `full-access` contributes an allow-all mode rule and omits the danger layer from the list. This is the only way to bypass danger rules.
-  - Agent-level `deny` rules are enforced separately, after evaluation, as a ceiling that no later layer can lift (used by R35 and R36).
-- R23. In `auto` mode, shell commands that `command_effect` classifies as read-only, and new-file creation inside the project root, run without prompting. Danger patterns (`rm -rf`, `sudo`, `git push --force`/`-f`, pipe-to-shell such as `curl … | sh`, paths matching `.env*`, `~/.ssh/**`, `*.pem`, `*.key`) always ask unless the mode is `full-access` (R22).
-- R24. Accessing a path outside the project root asks with permission `external_directory`, unless allowed by a rule.
+- R22. Permission rules, approvals and modes decide whether a call runs, asks or is denied, as `2026-12-13-cx-m2a-permissions-design.md` (R6) says: any "deny" wins; then danger, the project's "ask", the last match of the user's rules and the approvals, and the mode. From M3 on, an agent's rules can only make this stricter (R36).
+- R23. In `auto` mode, edits in the project and commands that cx knows as read-only run without a prompt. Dangerous commands and secret files always ask unless the mode is `full-access`. Both lists are in `2026-12-13-cx-m2a-permissions-design.md` (R10–R13).
+- R24. Reading or editing a path outside the project root asks, unless a rule or an approval allows it (`2026-12-13-cx-m2a-permissions-design.md`, R1, R16, R21).
 - R25. Hooks for events SessionStart, UserPromptSubmit, PreToolUse, PostToolUse, PreCompact, Stop, SubagentStop, and Notification run as external commands: JSON on stdin, JSON on stdout, default timeout 60 s. The JSON field names and exit-code meanings match Claude Code's hook format:
   - exit 0 with optional JSON output: proceed, unless the JSON gives a `deny` or `ask` decision;
   - exit 2: block, with stderr fed back to the model as the reason;
@@ -152,8 +149,8 @@ This is the umbrella architecture spec. Each milestone (M1–M4, see Design §11
 - R28. `cx` (no subcommand) starts the inline UI. Finished transcript blocks are written to normal terminal scrollback; only the live region is redrawn.
 - R29. The inline UI supports markdown rendering, diffs for edits, short tool cards (Ctrl-O prints the full output), `@file` completion, slash commands (`/model`, `/clear`, `/resume`, `/cost` in M1; `/mode`, shift-tab mode cycling, and `/compact` added in M2; `/agents` and `/mcp` added in M3), and a footer showing model, mode, context %, and session cost.
 - R30. All external text is stripped of terminal control sequences before rendering.
-- R31. `cx ask "<prompt>" [--json] [--model M] [--yes]` runs one turn headlessly (`--mode X` added in M2).
-  - `--yes` answers every permission `ask` with allow for that run. In M2 and later, danger-rule asks still deny under `--yes` unless the mode is `full-access`.
+- R31. `cx ask "<prompt>" [--json] [--model M] [--yes]` runs one turn headlessly, in the mode `--mode` names.
+  - `--yes` runs every call that would ask, except dangerous ones and those that a "deny" rule may cover (`2026-12-13-cx-m2a-permissions-design.md`, R23).
   - M1a e2e tests that need write, edit, or shell use `--yes`. and appends piped stdin to the prompt. `--json` emits one NDJSON object per agent event. Exit code is 0 on success, 1 on error, and 2 when a required permission was denied because no one could answer the prompt.
 - R32. `cx acp` implements the Agent Client Protocol over stdio: initialize, new/load session, prompt with streamed session updates, cancel, and `request_permission` for approvals.
 
@@ -170,7 +167,7 @@ This is the umbrella architecture spec. Each milestone (M1–M4, see Design §11
 
 **Config and privacy**
 - R40. Config layers merge deeply in this order: `~/.cx/config.jsonc` → project files from the git root down to the cwd (`cx.jsonc`, then `.cx/config.jsonc`) → `CX_CONFIG_CONTENT`. `instructions` arrays are concatenated and deduplicated. `schema/config.json` (JSON Schema draft-07) is generated by `task schema`, and CI fails if it is stale.
-- R41. Project-level config that sets credentials, `permission_mode: "full-access"`, or hook commands outside the project is ignored with a warning. Hooks defined in project config require a one-time trust prompt per project.
+- R41. Project-level config that sets credentials, `permission_mode`, "allow" rules, or hook commands outside the project is ignored with a warning (`2026-12-13-cx-m2a-permissions-design.md`, R22). Hooks defined in project config require a one-time trust prompt per project.
 - R42. cx makes no outbound network connection except to the destinations listed in Global Constraints. It has no telemetry, analytics, crash reporting, or update-check code.
 
 ## Design
@@ -238,7 +235,7 @@ surface → agent.runTurn
   loop step = 1..cap:
     req = prompt.assemble(session, tools_visible)
     gateway.stream(req) ─Event→ session.append + sink.onEvent
-    on tool_call_end: hooks.PreToolUse → permissions.evaluate → (ask via sink) → admitted
+    on tool_call_end: hooks.PreToolUse → permissions.decide → (ask via sink) → admitted
     batch: read-effect calls in parallel (std.Io group), others sequential
     each result: cap → blob → session.append → hooks.PostToolUse → sink.onToolResult
     if finish != tool_calls: hooks.Stop (deny ⇒ synthesize follow-up) → break
@@ -281,12 +278,8 @@ Config: `provider.google-cloud.{project, location}` (default `location: "global"
 
 ### 6. Permissions
 
-- **`permissions.evaluate`:** a pure function `(layers, request{tool, pattern, path, effect, command_effect}) → allow|deny|ask{reason}`. Evaluation follows R22 exactly:
-  1. Concatenate the layers in order: mode, agent, config, session, danger (danger omitted in `full-access`).
-  2. Take the last matching rule; default `ask`.
-  3. Apply the agent deny ceiling.
-- **Session grants:** "Always allow" adds a session-layer rule, and the user can choose to persist it to `~/.cx/config.jsonc` (never to project config).
-- **M1 default:** before M2, allow `read`-effect calls and ask for everything else. Interactive surfaces prompt; `cx ask --yes` approves all asks (R31).
+- `2026-12-13-cx-m2a-permissions-design.md` has the design. `permissions.decide` is a pure function of rules, approvals, mode and the facts about a call; `tools/targets.zig` collects the facts, and `agent/gate.zig` asks the user.
+- **Agents (M3):** the deny ceiling of R36 is one more list of rules that is looked at before everything else.
 
 ### 7. Sessions
 
@@ -378,7 +371,7 @@ M1a and M1b are separate milestone specs and plans. M1a is fully usable headless
 
 ### 13. Testing
 
-- **Unit tests:** inline per file (`task test`). Pure modules (recovery, permissions.evaluate, command_effect, compactor.plan) use table-driven tests.
+- **Unit tests:** inline per file (`task test`). Pure modules (recovery, permissions.decide, compactor.plan) use table-driven tests.
 - **Protocol tests:** recorded SSE fixtures in `tests/fixtures/<protocol>/`.
 - **Fake provider:** `--provider fake --fake-script <file>` replays scripted events for deterministic loop, permission, resume, and cancel tests.
 - **E2E:** `tests/e2e/` drives the built binary (headless and pty).
@@ -408,14 +401,9 @@ M1a and M1b are separate milestone specs and plans. M1a is fully usable headless
 - R19 → An e2e test edits without a prior read and gets an error; read, modify externally, then edit, and gets an error.
 - R20 → A tool producing 100 KB returns a ≤ 32 KiB preview plus handle, and `read_tool_result` returns the remaining bytes.
 - R21 → A test asserts no child process spawns during `grep`/`glob`, and an ignored file is not returned.
-- R22 → Table tests over `permissions.evaluate`:
-  - a session grant overrides a config deny;
-  - a danger rule overrides a session allow;
-  - `full-access` bypasses danger;
-  - the agent deny ceiling holds against a session allow;
-  - no match gives `ask`.
+- R22 → The acceptance criteria of R6 in `2026-12-13-cx-m2a-permissions-design.md`; in M3, the agent deny ceiling holds against an approval.
 - R23 → In `auto`, `git status` runs unprompted, `rm -rf build` asks, and `cat .env` asks. In `full-access`, none ask.
-- R24 → Reading `/etc/hosts` asks `external_directory`. An allow rule suppresses the ask.
+- R24 → Reading `/etc/hosts` asks. An "allow" rule for it suppresses the question.
 - R25 → A Claude Code-format PreToolUse hook script that returns deny blocks a `shell` call. A hook exiting 2 blocks and its stderr reaches the model. A hook exiting 1, or sleeping past its timeout, lets the call proceed with a logged warning.
 - R26 → The system prompt contains the skill name/description but not the body. The `skill` tool returns the body.
 - R27 → A unit test of the estimator (reported usage + bytes÷4) passes. A fake-provider session pushed past 80% triggers compaction. User messages are unchanged and pruned outputs are retrievable via handle.
```

Create `docs/permissions.md`:

````markdown
# Permissions

Before a tool runs, cx decides: run it, ask you, or refuse it. The mode says what runs without a question. Rules in your config and approvals that you give in a prompt change that for single commands, files and sites.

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

The footer shows the mode. A change also counts for the rest of a running turn, but not for a question that is already open.

Edits of `.git`, `.cx` and `cx.jsonc`, in any folder, ask in every mode but `full-access`: they change what git and cx do. If your project is your home folder, a folder above it, or `/`, every edit counts as outside the project.

## What always asks

Some calls ask in every mode but `full-access`, whatever you have approved or allowed before:

- **Secret files:** `.env` and `.env.*` (but not `.env.example`, `.env.sample` and `.env.template`), `*.pem`, `*.key`, `id_rsa*`, `id_ecdsa*` and `id_ed25519*` (but not `*.pub`), `.netrc`, `.git-credentials`, `.pypirc`, `~/.npmrc`, and everything in `~/.ssh`, `~/.aws`, `~/.gnupg`, `~/.kube`, `~/.docker`, `~/.config/gcloud` and `~/.config/gh`. This counts for the tools that read and edit files, and for commands that name such a file. `grep` leaves them out of a search and says so.
- **Dangerous commands:** `rm` with both `-r` and `-f`; `sudo`, `doas`, `su`; a `git push` that overwrites or deletes; a shell that reads a pipe, such as `curl … | sh`; `mkfs`; `dd` to a device; `chmod` with `777`, `a+w` or `o+w`.

This list is there for accidents, not for attacks. A script, or another program, can do the same things without cx noticing. In `auto` such commands ask anyway, because cx does not know them as commands that only read.

cx's own sign-ins, sessions and config are closed to the file tools in every mode, see [the UI guide](ui.md#permission-prompts).

## Commands that only read

In `auto`, these run without a question, with their usual options, and only on files in the project: `ls`, `pwd`, `cat`, `head`, `tail`, `wc`, `file`, `stat`, `which`, `echo`, `uname`, `basename`, `dirname`, `true`, `grep`, and `git` with `status`, `diff`, `show`, `log`, `rev-parse` or `branch`.

They may be joined with `|`, `&&` and `;`. A line with anything else in it asks: variables, `*`, redirections to a file, `grep -r`, `tail -f`. cx asks too when it is not sure, for example with fish as your shell, or when a program of that name lies in the project.

`git` can start other programs through its settings. cx reads the settings of the repository first, and asks when it finds one that it does not know. `git diff`, `git log -p` and `git show` can print a secret file that is tracked by git.

Builds and tests ask in `auto`, because they run code that the model may just have written. You can approve them once for the project.

## Approving more than one call

The prompt offers up to four keys:

| Key | What it does |
|---|---|
| `y` | allows this call |
| `a` | allows calls like this one in this session |
| `p` | allows calls like this one in this project, also later |
| `n` | refuses |

After `a` or `p`, cx first shows exactly what it will remember. `y` remembers it and runs the call. `n` and Esc go back.

| For | cx remembers |
|---|---|
| an edit in the project | all edits in the project (`a` only) |
| a file outside the project | its folder with everything in it, for reading or for editing |
| a web page | the site, such as `docs.example.com` |
| a well-known command | its beginning, shown as `zig build test …`: any words may follow |
| any other command | exactly these words |

A remembered beginning also covers arguments that you have not seen. `a` and `p` are missing when cx cannot describe the call with one approval, for a command with more than one part, and for what always asks.

`/clear`, `/resume` and leaving end the approvals of a session. Those of a project are in `~/.cx/permissions.json`. If another project later takes the same folder, it gets them too. `/permissions` lists everything, and lets you remove an approval.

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
| `shell` | the words of a command. `*` as the last word stands for any further words. |
| `web` | a site, or `*.` and a domain for the domain and everything below it. "ask" and "deny" then cover every port, "allow" only the usual one. |
| `*` | none: all tools |

Without a `pattern`, a rule covers everything of its tool. A file may have 500 rules.

- "deny" always wins, in every mode.
- Of the other rules, the last one that matches decides. An approval that you gave in a prompt comes after your rules.
- "ask" and "deny" match when any part of a command line matches. "allow" matches only a line that is one simple command, so `allow zig build *` does not cover `zig build && curl x`.
- "allow" does not lift what always asks, and covers `.git`, `.cx` and `cx.jsonc` only when the pattern names them without `*`: `allow edit src` does not cover `src/.git`.
- When cx cannot read a command line and a "deny" rule could cover it, it asks, in every mode.

### Rules of a project

`cx.jsonc` and `.cx/config.jsonc` may have "ask" and "deny" rules, and they hold in every mode. "allow" and `permission_mode` are ignored there with a warning: a project that you have just cloned must not decide what runs. When cx does not understand a project's rule, it asks before every call that the rule could deny.

## Without a terminal

`cx ask` cannot ask, so it refuses what would ask, and ends with exit code 2. That includes reading outside the project.

- `--mode` chooses another mode.
- `--yes` runs what would ask, but not what always asks, and not a command that a "deny" rule might cover.
- `--mode full-access` runs everything that no rule refuses or asks for; with `--yes`, also what a rule asks for.

## Web pages

When a page sends cx to another site, or from `https` to `http`, cx does not follow. The model gets the new address and has to ask for it.
````

Patch `docs/ui.md`:

```diff
--- a/docs/ui.md
+++ b/docs/ui.md
@@ -18,6 +18,7 @@ Without a terminal, or with `TERM=dumb`, `cx` prints its help, and with `-c`, `-
 | Up, Down | at the first and last line, earlier messages of this session |
 | Ctrl-A, Ctrl-E | start of the line, end of the line |
 | Ctrl-W, Ctrl-U, Ctrl-K | delete a word, delete to the start of the line, delete to its end |
+| Shift-Tab | goes to the next permission mode: `ask`, `accept-edits`, `auto` |
 | Esc | stops the turn. A waiting message comes back into the composer. While an `@` list is open, the first Esc only closes the list, and the second one stops the turn. |
 | Ctrl-C | stops the turn; without one, it clears the text; twice within 2 seconds with no text, it quits |
 | Ctrl-D | quits when the composer is empty and no turn runs |
@@ -30,6 +31,8 @@ A paste never sends a message. If the end of a paste gets lost, cx says so, and
 | Command | What it does |
 |---|---|
 | `/model` | a list of models; `/model provider/model` takes any model, also one that is not in the list |
+| `/mode` | a list of permission modes; `/mode auto` sets one, see [Permissions](permissions.md) |
+| `/permissions` | shows the mode, rules and approvals, and removes an approval |
 | `/clear` | starts a new session |
 | `/resume` | a list of the project's other sessions, at most the 50 used last |
 | `/cost` | tokens and estimated cost per model |
@@ -38,19 +41,19 @@ A paste never sends a message. If the end of a paste gets lost, cx says so, and
 
 To send a message that starts with `/`, type `//`.
 
-In the lists of `/model` and `/resume`, type to filter, and choose with the arrow keys and Enter or Tab. Enter and Tab choose only a row that you have seen: when you press them before the list is on the screen, nothing is chosen. Esc closes the list. A paste goes into your draft, not into the list.
+In the lists, type to filter, and choose with the arrow keys and Enter or Tab. Enter and Tab choose only a row that you have seen: when you press them before the list is on the screen, nothing is chosen. Esc closes the list. A paste goes into your draft, not into the list.
 
-`/model`, `/clear` and `/resume` do not work while a turn runs. `/clear`, and choosing a session with `/resume`, stop background jobs. Files that the model has read count as not read, so it must read them again before it can change them. Text that you typed and did not send is kept: in the composer, or with the Up key.
+`/model`, `/clear` and `/resume` do not work while a turn runs. `/clear`, and choosing a session with `/resume`, stop background jobs and end the approvals of the session. The mode stays. Files that the model has read count as not read, so it must read them again before it can change them. Text that you typed and did not send is kept: in the composer, or with the Up key.
 
 Costs are estimates from list prices that are part of cx. Models without a price, and subscriptions, show tokens only.
 
 ## Permission prompts
 
-Some tools run without asking. `read`, `glob` and `grep` read and search files, also outside the project. Some files are closed to them, and to the tools that change files: in `~/.cx` the stored sign-ins (`auth.json`), the sessions and your config (`config.jsonc`, also when it is a link, and copies of it whose name starts with `config.json`), and on Linux the environment of processes (`/proc/<pid>/environ`). They are closed under every name that the system has for them, such as a symlink, `/System/Volumes/Data/...` on macOS or a bind mount, and the sign-ins and the config also as hard links. A hard link that you make to a session log, and a copy elsewhere, such as a backup, are not recognised. When cx cannot tell whether a path leads to one of these files, it refuses it too. Everything else that you can read is open to them, also the project's own config and an API key in a `.env` file. Commands that you allow can read every file that you can read. `todo` keeps the model's task list, `question` asks you something, and `read_tool_result` reads the rest of a long tool output. What these tools return goes to the model provider.
+What runs without a question depends on the mode, your rules and your approvals: see [Permissions](permissions.md). In the mode `ask`, reading and searching in the project does. Some files are closed to them, and to the tools that change files: in `~/.cx` the stored sign-ins (`auth.json`), the sessions and your config (`config.jsonc`, also when it is a link, and copies of it whose name starts with `config.json`), and on Linux the environment of processes (`/proc/<pid>/environ`). They are closed under every name that the system has for them, such as a symlink, `/System/Volumes/Data/...` on macOS or a bind mount, and the sign-ins and the config also as hard links. A hard link that you make to a session log, and a copy elsewhere, such as a backup, are not recognised. When cx cannot tell whether a path leads to one of these files, it refuses it too. Commands that run can read every file that you can read. `todo` keeps the model's task list, `question` asks you something, and `read_tool_result` reads the rest of a long tool output. What these tools return goes to the model provider.
 
-Before a tool writes a file, runs a command or fetches a web page, cx shows what it would do: the diff, the whole command, or the address. `y` allows it once, `n` denies it, Esc stops the turn. When it does not fit on the screen, cx says how many lines are missing, and Ctrl-O prints them all, up to 20,000 lines.
+When a tool needs your permission, cx shows what it would do: the diff, the whole command, or the address, and why it asks when that is not just the mode. `y` allows it once, `n` denies it, Esc stops the turn. `a` and `p` allow calls like this one in the session or in the project: cx first shows what it will remember, `y` confirms that, and `n` or Esc goes back. When it does not fit on the screen, cx says how many lines are missing, and Ctrl-O prints them all, up to 20,000 lines.
 
-`y` and `n` answer only when the prompt has been on the screen for 300 ms and you have typed nothing for one second. A `y` or `n` that comes too early goes into your draft, and cx tells you to wait a second and press it again. Any other letter goes into your draft too, and so does a paste, which never answers a prompt. Enter does nothing for 300 ms after your answer, so that it does not send a draft that you have not finished.
+These keys answer only when the prompt has been on the screen for 300 ms and you have typed nothing for one second. One that comes too early goes into your draft, and cx tells you to wait a second and press it again. After `a` or `p`, the `y` that confirms needs only the 300 ms. Any other letter goes into your draft too, and so does a paste, which never answers a prompt. Enter does nothing for 300 ms after your answer, so that it does not send a draft that you have not finished.
 
 Take care when you pause while you type a message. If a prompt is open and you go on after a second, the next letter counts, also in the middle of a word: if the next letter you type is `y`, it allows the call, and `n` denies it.
 
```

- [ ] **Step 4: Run the tests.**

Run: `task test`
Expected: exit 0, with `R29: the documentation names the modes, programs, secret files and commands`.

- [ ] **Step 5: Check the main spec.**

Run: `grep -n -i "session grant" docs/orchestration/specs/2026-12-11-cx-architecture-design.md; grep -c "m2a-permissions-design" docs/orchestration/specs/2026-12-11-cx-architecture-design.md`
Expected: no line from the first, and at least 5 from the second.

- [ ] **Step 6: Run the Linux tests that need mounts, if Docker is there.**

CI runs the tests as an ordinary user, where the bind-mount tests skip. Build the tests for Linux, copy the tree and the test binary into a container that has `git` and `mount`, with `--network none --cap-add SYS_ADMIN --security-opt apparmor=unconfined`, and run the binary in the copy. When the plan was written: 892 passed, 9 skipped, 0 failed on Linux arm64. Without Docker, say in the report that this was not run.

- [ ] **Step 7: Check everything and commit.**

Run: `task ci`
Expected: exit 0.

```bash
git add -A && git status --short
git commit -m "docs: modes, rules and approvals"
```
