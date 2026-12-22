const std = @import("std");
const build_options = @import("build_options");

pub const version = build_options.version;

pub const text =
    \\cx - a lightweight agentic coding harness
    \\
    \\Usage:
    \\  cx [-c | -r <id>] [--model <p/m>] [--mode <mode>] [--agent <name>]
    \\                                Open the interactive UI
    \\  cx ask [options] "<prompt>"   Run one headless turn
    \\  cx acp [--model <p/m>] [--mode <mode>]
    \\                                Serve the Agent Client Protocol on stdio,
    \\                                for editors such as Zed
    \\  cx auth login <provider>      Sign in (chatgpt, copilot, google-cloud)
    \\                                or store an API key
    \\  cx auth list                  List stored credentials
    \\  cx auth logout <provider>     Remove a stored credential
    \\  cx agent list                 List the agents and where they come from
    \\  cx worktree list              List cx's git worktrees
    \\  cx worktree create [name]     Make a worktree on a new branch cx/<name>
    \\  cx worktree remove <name> [--force]
    \\                                Remove a worktree and its branch
    \\  cx workflow plan|sdd|tdd <file> [--dry-run] [--check "<cmd>" | --no-check]
    \\                                Carry out a plan's tasks on a branch of
    \\                                their own; see docs/workflows.md
    \\  cx --version                  Print the version
    \\  cx --help                     Print this help
    \\
    \\ask options (--model, --mode, --agent, -c and -r also without ask):
    \\  --json            Emit NDJSON events
    \\  --model <p/m>     provider/model, e.g. anthropic/claude-sonnet-5-5
    \\  --mode <mode>     What runs without asking: ask, accept-edits, auto or
    \\                    full-access
    \\  --agent <name>    The primary agent: build, plan or your own
    \\  --yes             Run what would ask, but nothing dangerous and no named
    \\                    secret file, and nothing a deny rule may cover
    \\  -c, --continue    Continue the newest session in this project
    \\  -r, --resume <id> Continue the given session
    \\  --trust-project   Run this project's hooks, MCP servers and language
    \\                    servers this time; stores no answer
    \\
    \\In the UI, /mode changes the mode and /permissions lists what is allowed.
    \\
;

test "help names every M1a subcommand" {
    for ([_][]const u8{ "cx ask", "cx acp", "cx auth login", "cx auth list", "cx auth logout", "cx agent list", "cx worktree list", "cx worktree create [name]", "cx worktree remove <name> [--force]", "cx workflow plan|sdd|tdd <file>", "--dry-run", "--yes", "--mode", "/mode", "/permissions", "--json", "--continue", "--resume" }) |needle| {
        try std.testing.expect(std.mem.indexOf(u8, text, needle) != null);
    }
}

test "the help fits into 80 columns" {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |l| if (l.len > 80) {
        std.debug.print("{d} columns: {s}\n", .{ l.len, l });
        return error.TooWide;
    };
}

test "version is semver" {
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, version, "."));
}

test "the --model example is in the built-in model table" {
    const models = @import("../gateway/gateway.zig").models;
    const tag = "e.g. ";
    const at = std.mem.indexOf(u8, text, tag).? + tag.len;
    const end = std.mem.indexOfScalarPos(u8, text, at, '\n').?;
    const ref = try models.splitRef(text[at..end]);
    for (models.table) |m| {
        if (std.mem.eql(u8, m.provider, ref.provider) and std.mem.eql(u8, m.id, ref.model)) return;
    }
    return error.ExampleModelNotInTable;
}

test "R29: the documentation names the modes, programs, secret files and commands" {
    const permissions = @import("../permissions/permissions.zig");
    const gpa = std.testing.allocator;
    const read = struct {
        fn f(path: []const u8) ![]const u8 {
            return std.Io.Dir.cwd().readFileAlloc(std.testing.io, path, std.testing.allocator, .limited(1 << 20));
        }
    }.f;
    const doc = try read("docs/permissions.md");
    defer gpa.free(doc);
    const has = struct {
        fn f(hay: []const u8, word: []const u8) !void {
            var buf: [64]u8 = undefined;
            if (std.mem.indexOf(u8, hay, try std.fmt.bufPrint(&buf, "`{s}`", .{word})) != null) return;
            std.debug.print("docs/permissions.md does not name {s}\n", .{word});
            return error.NotDocumented;
        }
    }.f;
    for (permissions.Mode.names) |m| try has(doc, m);
    for (permissions.read_only.programs) |p| try has(doc, p.name);
    for ([_][]const u8{ "status", "diff", "show", "log", "rev-parse", "branch" }) |g| try has(doc, g);
    const secret = permissions.danger.secret;
    for (secret.names ++ secret.examples) |n| try has(doc, n);
    inline for (secret.endings) |n| try has(doc, "*" ++ n);
    inline for (secret.keys) |n| try has(doc, n ++ "*");
    inline for (secret.in_home) |n| try has(doc, "~/" ++ n);
    for ([_][]const u8{ "docs/ui.md", "README.md" }) |path| {
        const text_ = try read(path);
        defer gpa.free(text_);
        try std.testing.expect(std.mem.indexOf(u8, text_, "permissions.md)") != null);
    }
}

test "R25: the documentation names /compact and every compaction setting" {
    const config = @import("../config/config.zig");
    const gpa = std.testing.allocator;
    const ui_doc = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, "docs/ui.md", gpa, .limited(1 << 20));
    defer gpa.free(ui_doc);
    try std.testing.expect(std.mem.indexOf(u8, ui_doc, "`/compact`") != null);
    const readme = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, "README.md", gpa, .limited(1 << 20));
    defer gpa.free(readme);
    inline for (comptime std.meta.fieldNames(config.Compaction)) |name| {
        errdefer std.debug.print("README.md does not name compaction.{s}\n", .{name});
        try std.testing.expect(std.mem.indexOf(u8, readme, "`" ++ name ++ "`") != null);
    }
}

test "R10: the help names --trust-project" {
    try std.testing.expect(std.mem.indexOf(u8, text, "--trust-project") != null);
}

test "M4a R30: --trust-project names the language servers" {
    try std.testing.expect(std.mem.indexOf(u8, text, "  --trust-project   Run this project's hooks, MCP servers and language\n                    servers this time; stores no answer\n") != null);
}

test "C1 R8: docs/ui.md says -c continues the session used last" {
    const gpa = std.testing.allocator;
    const doc = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, "docs/ui.md", gpa, .limited(1 << 20));
    defer gpa.free(doc);
    try std.testing.expect(std.mem.indexOf(u8, doc, "`cx -c` continues the project's session that you used last") != null);
    try std.testing.expect(std.mem.indexOf(u8, doc, "even if you have used an older one since") == null);
}

test "C1 R10: docs/agents.md states the start order of the model" {
    const gpa = std.testing.allocator;
    const doc = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, "docs/agents.md", gpa, .limited(1 << 20));
    defer gpa.free(doc);
    try std.testing.expect(std.mem.indexOf(u8, doc, "The order for the first model is `--model`; the model of the agent that `--agent` chose; the session's model; the model of the session's agent or of `default_agent`; `model` in config; then `CX_MODEL`.") != null);
}

test "ML R7: docs/ui.md and docs/providers.md say what /model lists" {
    const gpa = std.testing.allocator;
    for ([_][2][]const u8{
        .{ "docs/ui.md", "It is the same list as the editor's (`cx acp`)." },
        .{ "docs/ui.md", "cx makes it once while it starts, so a provider you sign in to elsewhere appears after a restart." },
        .{ "docs/providers.md", "`/model` in the terminal and the editor's model picker (`cx acp`) list the same models:" },
        .{ "docs/providers.md", "In the terminal, cx makes the list once while it starts, so a provider you sign in to elsewhere appears after a restart." },
    }) |c| {
        const doc = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, c[0], gpa, .limited(1 << 20));
        defer gpa.free(doc);
        errdefer std.debug.print("{s} does not say: {s}\n", .{ c[0], c[1] });
        try std.testing.expect(std.mem.indexOf(u8, doc, c[1]) != null);
    }
}

test "ML R14: docs/providers.md names vertex as google-cloud and ends it as a custom provider" {
    const gpa = std.testing.allocator;
    const doc = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, "docs/providers.md", gpa, .limited(1 << 20));
    defer gpa.free(doc);
    try std.testing.expect(std.mem.indexOf(u8, doc, "`vertex` is another name for `google-cloud`") != null);
    try std.testing.expect(std.mem.indexOf(u8, doc, "so `vertex` can no longer name a custom provider") != null);
}

test "LA R9: docs/ui.md describes the status row, the running tools, the card summary and the turn's last line" {
    const gpa = std.testing.allocator;
    const doc = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, "docs/ui.md", gpa, .limited(1 << 20));
    defer gpa.free(doc);
    for ([_][]const u8{
        "## While a turn runs",
        "`• thinking · 1m 12s · 4.5k tokens`",
        "continues on a second, indented row that starts with `↳`",
        "the last row says `+ 2 more running`",
        "`✓ edit  src/foo.zig  +42 −7  (12 ms)`",
        "`done in 1m 12s · 3 tools · 2 files changed +12 −3 · 4.5k tokens · $0.0400`",
    }) |want| {
        errdefer std.debug.print("docs/ui.md does not say: {s}\n", .{want});
        try std.testing.expect(std.mem.indexOf(u8, doc, want) != null);
    }
}
