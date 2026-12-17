//! Agents (M3b R1, R2, R4, R6): what an agent is, the built-ins, the tool names a definition
//! may give, and the checks a definition must pass.
const std = @import("std");
const shared = @import("../shared/shared.zig");
const permissions = @import("../permissions/permissions.zig");
const config = @import("../config/config.zig");

pub const max_name_bytes = 32;
pub const max_description_chars = 1024;
/// R35: of prompt per agent.
pub const max_prompt_bytes = 64 * 1024;
pub const max_tools = 256;
pub const max_rules = config.agent_rules.max_rules;
pub const max_steps = 10_000;
/// R22, R35: children that run at once, and `task` calls that may start in one turn.
pub const max_children = 4;
pub const max_tasks_per_turn = 32;

pub const bad_name = "name must be 1 to 32 of a-z, 0-9 and -, not starting with -";
pub const no_description = "a new agent needs a description";
pub const bad_description = "description must be 1 to 1,024 characters";
pub const bad_mode = "mode must be primary, subagent or all";
pub const big_prompt = "the prompt is over 64 KiB";
pub const many_tools = "more than 256 tools entries";
pub const many_rules = "more than 500 permissions rules";
pub const allow_rule_text = "an agent's rules can only ask or deny";
pub const bad_steps = "steps must be a whole number from 1 to 10000";
pub const bad_model = "model must be provider/model or inherit";

/// `internal`: only `title` and `compaction`; no definition can set it (R1).
pub const Mode = enum { primary, subagent, all, internal };

/// Which subagents `task` may start: every one, or only these.
pub const Tasks = union(enum) { every, only: []const []const u8 };

/// An agent's `tools` (R6). Without a `tools` field: every tool and every subagent.
pub const Allow = struct {
    all: bool = true,
    /// Tool names (cx's), `mcp__` names and globs; `toolbox` and the `task` entries are kept
    /// for `cx agent list` but are read through `tasks` and Task 5's `toolbox` rule.
    entries: []const []const u8 = &.{},
    tasks: ?Tasks = .every,

    pub fn offers(self: Allow, name: []const u8) bool {
        if (std.mem.eql(u8, name, "task")) return self.tasks != null;
        if (self.all) return true;
        for (self.entries) |e| {
            if (std.mem.eql(u8, e, "toolbox") or std.mem.eql(u8, e, "task") or std.mem.startsWith(u8, e, "task(")) continue;
            if (isGlob(e)) {
                if (shared.wildmatch.match(e, name, .{})) return true;
            } else if (std.mem.eql(u8, e, name)) return true;
        }
        return false;
    }

    /// Whether `task` may start `agent` (R6, R15).
    pub fn mayStart(self: Allow, agent: []const u8) bool {
        const t = self.tasks orelse return false;
        return switch (t) {
            .every => true,
            .only => |names| for (names) |n| {
                if (std.mem.eql(u8, n, agent)) break true;
            } else false,
        };
    }
};

/// Where an agent's prompt came from: a project file's is framed as data (R8).
pub const PromptSource = enum { user, project };

pub const Agent = struct {
    name: []const u8,
    /// One line.
    description: []const u8 = "",
    mode: Mode = .subagent,
    /// `provider/model`; null: the conversation's model.
    model: ?[]const u8 = null,
    prompt: []const u8 = "",
    prompt_source: PromptSource = .user,
    /// The project file of a project prompt, as shown (`.cx/agents/x.md`).
    prompt_path: []const u8 = "",
    tools: Allow = .{},
    rules: []const permissions.Rule = &.{},
    /// Null: `max_steps`.
    steps: ?u32 = null,
    hidden: bool = false,
    /// `built-in`, `~/.cx/config.jsonc`, `CX_CONFIG_CONTENT`, `~/.cx/agents/x.md`, `.cx/agents/x.md`.
    source: []const u8 = "built-in",
    /// The source this one replaced (R11).
    overrides: ?[]const u8 = null,
    /// Only `title`: `"disable": true` (R12).
    disabled: bool = false,

    /// R9: may be the primary agent.
    pub fn usableAsPrimary(a: Agent) bool {
        return a.mode == .primary or a.mode == .all;
    }
};

const read_only_rules = [_]permissions.Rule{
    .{ .tool = .edit, .action = .deny, .source = "built-in" },
    .{ .tool = .shell, .action = .deny, .source = "built-in" },
    .{ .tool = .mcp, .action = .deny, .source = "built-in" },
};

pub const plan_prompt =
    \\You are in plan mode. Read and search the code, ask what is unclear, and write a plan the
    \\user can approve: the files to change, what changes in each, the order, and how to test it.
    \\Change no file and run no command; edits, shell commands and MCP tools are denied in this mode.
;

pub const explore_prompt =
    \\You search a codebase fast. Use glob and grep to find what was asked, read only what you
    \\need, and answer with file paths and line numbers (path:line) and a short note for each.
    \\Change nothing.
;

pub const general_prompt =
    \\You carry out a multi-step task on your own: research, then make the changes it needs, then
    \\check them. When you are done, answer with what you found and what you changed, file by file.
;

/// R2, in this order.
pub const builtins = [_]Agent{
    .{ .name = "build", .description = "Builds and changes things with every tool (the default)", .mode = .primary },
    .{
        .name = "plan",
        .description = "Plans the work: reads and searches, changes no file",
        .mode = .primary,
        .prompt = plan_prompt,
        .tools = .{ .all = false, .entries = &.{ "read", "glob", "grep", "skill", "todo", "question", "read_tool_result", "web_fetch", "web_search", "task(explore)" }, .tasks = .{ .only = &.{"explore"} } },
        .rules = &read_only_rules,
    },
    .{
        .name = "explore",
        .description = "Searches the codebase fast and reports paths and line numbers",
        .prompt = explore_prompt,
        .tools = .{ .all = false, .entries = &.{ "read", "glob", "grep", "read_tool_result" }, .tasks = null },
        .rules = &read_only_rules,
        .steps = 100,
    },
    .{
        .name = "general",
        .description = "Researches and makes changes in several steps on its own",
        .prompt = general_prompt,
        .tools = .{ .all = false, .entries = &.{"*"}, .tasks = null },
    },
    .{ .name = "title", .description = "Writes a session's title after its first turn", .mode = .internal, .hidden = true, .tools = .{ .all = false, .tasks = null } },
    .{ .name = "compaction", .description = "Summarizes a conversation when it is compacted", .mode = .internal, .hidden = true, .tools = .{ .all = false, .tasks = null } },
};

/// What one definition sets; from the user's config or an agent file.
pub const Def = config.agent_rules.Entry;

pub fn validName(n: []const u8) bool {
    if (n.len == 0 or n.len > max_name_bytes or n[0] == '-') return false;
    for (n) |c| if (!(std.ascii.isLower(c) or std.ascii.isDigit(c) or c == '-')) return false;
    return true;
}

fn isGlob(e: []const u8) bool {
    return std.mem.indexOfAny(u8, e, "*?[") != null;
}

const cx_names = [_][]const u8{ "read", "write", "edit", "apply_patch", "glob", "grep", "shell", "web_fetch", "web_search", "todo", "question", "read_tool_result", "skill", "toolbox", "task" };
const claude_names = [_][2][]const u8{
    .{ "Read", "read" },            .{ "Write", "write" },    .{ "Edit", "edit" },   .{ "MultiEdit", "edit" },
    .{ "Glob", "glob" },            .{ "Grep", "grep" },      .{ "Bash", "shell" },  .{ "WebFetch", "web_fetch" },
    .{ "WebSearch", "web_search" }, .{ "TodoWrite", "todo" }, .{ "Skill", "skill" }, .{ "Task", "task" },
};
const dropped_names = [_][]const u8{ "NotebookEdit", "NotebookRead", "LS", "BashOutput", "KillShell", "KillBash", "ExitPlanMode", "SlashCommand" };

/// One `tools` entry as R4 reads it: the name cx uses, a Claude Code name without a cx tool
/// (dropped with a note), or not accepted (the agent is skipped).
pub const Name = union(enum) { ok: []const u8, dropped, bad };

pub fn toolName(a: std.mem.Allocator, entry: []const u8) error{OutOfMemory}!Name {
    const e = std.mem.trim(u8, entry, " \t");
    for (cx_names) |n| if (std.mem.eql(u8, e, n)) return .{ .ok = n };
    for (claude_names) |c| if (std.mem.eql(u8, e, c[0])) return .{ .ok = c[1] };
    for (dropped_names) |d| if (std.mem.eql(u8, e, d)) return .dropped;
    if (std.mem.startsWith(u8, e, "task(") or std.mem.startsWith(u8, e, "Task(")) return taskEntry(a, e);
    for (e) |c| if (!(std.ascii.isAlphanumeric(c) or c == '_' or c == '-' or c == '*' or c == '?' or c == '[' or c == ']')) return .bad;
    if (std.mem.startsWith(u8, e, "mcp__") and e.len > "mcp__".len) return .{ .ok = e };
    if (e.len > 0 and isGlob(e)) return .{ .ok = e };
    return .bad;
}

/// `task(a, b)` with each name valid, written as `task(a, b)`.
fn taskEntry(a: std.mem.Allocator, e: []const u8) error{OutOfMemory}!Name {
    if (!std.mem.endsWith(u8, e, ")")) return .bad;
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "task(");
    var it = std.mem.splitScalar(u8, e["task(".len .. e.len - 1], ',');
    var n: usize = 0;
    while (it.next()) |raw| : (n += 1) {
        const name = std.mem.trim(u8, raw, " \t");
        if (!validName(name)) return .bad;
        if (n > 0) try out.appendSlice(a, ", ");
        try out.appendSlice(a, name);
    }
    try out.append(a, ')');
    return .{ .ok = out.items };
}

/// The allowlist of names `toolName` accepted.
fn allowOf(a: std.mem.Allocator, names: []const []const u8) error{OutOfMemory}!Allow {
    var tasks: ?Tasks = null;
    var only: std.ArrayList([]const u8) = .empty;
    for (names) |n| {
        if (std.mem.eql(u8, n, "task")) {
            tasks = .every;
        } else if (std.mem.startsWith(u8, n, "task(")) {
            var it = std.mem.splitSequence(u8, n["task(".len .. n.len - 1], ", ");
            while (it.next()) |x| try only.append(a, x);
        }
    }
    if (tasks == null and only.items.len > 0) tasks = .{ .only = only.items };
    return .{ .all = false, .entries = names, .tasks = tasks };
}

pub const Built = union(enum) {
    /// `dropped`: Claude Code names without a cx tool, for a note each (R4).
    ok: struct { agent: Agent, dropped: []const []const u8 },
    bad: []const u8,
};

/// R1 and R4 for `def`, over `base` (an override, R3: what `def` does not set stays) or alone
/// (a new agent). `title` and `compaction` never come here (Task 3).
pub fn build(a: std.mem.Allocator, def: Def, base: ?Agent) error{OutOfMemory}!Built {
    if (!validName(def.name)) return .{ .bad = bad_name };
    var out: Agent = base orelse .{ .name = def.name };
    out.source = def.source;
    out.overrides = if (base) |b| b.source else null;
    if (def.disable != null) return .{ .bad = "disable is only for title" };
    if (def.description) |d| {
        const line = try shared.sanitize.line(a, d);
        const chars = std.unicode.utf8CountCodepoints(line) catch return .{ .bad = bad_description };
        if (chars == 0 or chars > max_description_chars) return .{ .bad = bad_description };
        out.description = line;
    } else if (base == null) return .{ .bad = no_description };
    if (def.mode) |m| out.mode = switch (std.meta.stringToEnum(enum { primary, subagent, all }, m) orelse return .{ .bad = bad_mode }) {
        .primary => .primary,
        .subagent => .subagent,
        .all => .all,
    };
    if (def.model) |m| out.model = if (m.len == 0 or std.mem.eql(u8, m, "inherit")) null else m;
    if (def.prompt) |p| {
        if (p.len > max_prompt_bytes) return .{ .bad = big_prompt };
        if (p.len > 0) out.prompt = p;
    }
    var dropped: std.ArrayList([]const u8) = .empty;
    if (def.tools) |list| {
        if (list.len > max_tools) return .{ .bad = many_tools };
        var names: std.ArrayList([]const u8) = .empty;
        for (list) |t| switch (try toolName(a, t)) {
            .ok => |n| try names.append(a, n),
            .dropped => try dropped.append(a, std.mem.trim(u8, t, " \t")),
            .bad => return .{ .bad = try std.fmt.allocPrint(a, "tool \"{s}\" is not one cx knows", .{shown(try shared.sanitize.line(a, t))}) },
        };
        out.tools = try allowOf(a, names.items);
    }
    if (def.rules) |r| {
        if (r.len > max_rules) return .{ .bad = many_rules };
        for (r) |x| if (x.action == .allow) return .{ .bad = allow_rule_text };
        out.rules = r;
    }
    if (def.steps) |s| out.steps = if (s >= 1 and s <= max_steps) @intCast(s) else return .{ .bad = bad_steps };
    if (def.hidden) |h| out.hidden = h;
    return .{ .ok = .{ .agent = out, .dropped = dropped.items } };
}

/// A name from a definition, cut to 64 bytes on a character boundary for a note.
pub fn shown(text: []const u8) []const u8 {
    if (text.len <= 64) return text;
    var n: usize = 64;
    while (n > 0 and text[n] & 0xC0 == 0x80) n -= 1;
    return text[0..n];
}

test "M3b R1: names" {
    for ([_][]const u8{ "a", "plan", "x-1", "0a", "abcdefghijklmnopqrstuvwxyz012345" }) |n| try std.testing.expect(validName(n));
    for ([_][]const u8{ "", "Foo", "-a", "a_b", "a b", "abcdefghijklmnopqrstuvwxyz0123456", "é" }) |n| try std.testing.expect(!validName(n));
}

test "M3b R2, R13: the built-ins, in order" {
    const names = [_][]const u8{ "build", "plan", "explore", "general", "title", "compaction" };
    const modes = [_]Mode{ .primary, .primary, .subagent, .subagent, .internal, .internal };
    for (builtins, names, modes) |b, n, m| {
        try std.testing.expectEqualStrings(n, b.name);
        try std.testing.expectEqual(m, b.mode);
        try std.testing.expectEqualStrings("built-in", b.source);
        try std.testing.expect(b.description.len > 0);
        try std.testing.expectEqual(m == .internal, b.hidden);
    }
    const build_ = builtins[0];
    try std.testing.expect(build_.tools.offers("write") and build_.tools.offers("mcp__a__b") and build_.tools.offers("task"));
    try std.testing.expectEqualStrings("", build_.prompt);
    const plan = builtins[1];
    for ([_][]const u8{ "read", "glob", "grep", "skill", "todo", "question", "read_tool_result", "web_fetch", "web_search", "task" }) |t| try std.testing.expect(plan.tools.offers(t));
    for ([_][]const u8{ "write", "edit", "apply_patch", "shell", "mcp__a__b", "toolbox" }) |t| try std.testing.expect(!plan.tools.offers(t));
    try std.testing.expect(plan.tools.mayStart("explore") and !plan.tools.mayStart("general"));
    try std.testing.expectEqual(@as(usize, 3), plan.rules.len);
    for (plan.rules, [_]@import("../permissions/permissions.zig").RuleTool{ .edit, .shell, .mcp }) |r, t| {
        try std.testing.expect(r.action == .deny and r.tool == t and r.pattern == null);
    }
    try std.testing.expect(std.mem.indexOf(u8, plan.prompt, "plan") != null);
    const explore = builtins[2];
    try std.testing.expectEqual(@as(?u32, 100), explore.steps);
    try std.testing.expect(explore.tools.offers("read_tool_result") and !explore.tools.offers("web_fetch") and !explore.tools.offers("task"));
    try std.testing.expectEqual(@as(usize, 3), explore.rules.len);
    const general = builtins[3];
    try std.testing.expect(general.tools.offers("write") and general.tools.offers("mcp__x__y") and !general.tools.offers("task"));
    try std.testing.expect(general.prompt.len > 0 and explore.prompt.len > 0);
}

test "M3b R4: tool names: cx's, Claude Code's, dropped and not accepted" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const C = struct { []const u8, ?[]const u8 };
    for ([_]C{
        .{ "read", "read" },                                      .{ "Bash", "shell" },                    .{ "Read", "read" },
        .{ "MultiEdit", "edit" },                                 .{ "WebFetch", "web_fetch" },            .{ "TodoWrite", "todo" },
        .{ "Task", "task" },                                      .{ "toolbox", "toolbox" },               .{ "web_search", "web_search" },
        .{ "mcp__github__x", "mcp__github__x" },                  .{ "mcp__github__*", "mcp__github__*" }, .{ "Task(explore)", "task(explore)" },
        .{ "task( explore ,general)", "task(explore, general)" }, .{ "*", "*" },                           .{ "re?d", "re?d" },
    }) |c| switch (try toolName(a, c[0])) {
        .ok => |n| try std.testing.expectEqualStrings(c[1].?, n),
        else => return error.NotAccepted,
    };
    for ([_][]const u8{ "NotebookEdit", "NotebookRead", "LS", "BashOutput", "KillShell", "KillBash", "ExitPlanMode", "SlashCommand" }) |n|
        try std.testing.expect(try toolName(a, n) == .dropped);
    for ([_][]const u8{ "Frobnicate", "", "mcp__", "task()", "task(Bad)", "rm -rf", "a,b" }) |n| try std.testing.expect(try toolName(a, n) == .bad);
}

test "M3b R6: an allowlist offers names, globs and mcp__ names; task only through task entries" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const r = try build(a, .{ .name = "x", .source = "s", .description = "X", .tools = &.{ "read", "mcp__github__*", "mcp__fs__read", "Task(explore)", "toolbox", "NotebookEdit" } }, null);
    const x = r.ok.agent;
    try std.testing.expectEqualStrings("NotebookEdit", r.ok.dropped[0]);
    try std.testing.expect(x.tools.offers("read") and !x.tools.offers("grep"));
    try std.testing.expect(x.tools.offers("mcp__github__issues") and !x.tools.offers("mcp__gitlab__issues"));
    try std.testing.expect(x.tools.offers("mcp__fs__read") and !x.tools.offers("mcp__fs__write"));
    try std.testing.expect(!x.tools.offers("toolbox"));
    try std.testing.expect(x.tools.offers("task") and x.tools.mayStart("explore") and !x.tools.mayStart("general"));
    const every = (try build(a, .{ .name = "y", .source = "s", .description = "Y", .tools = &.{ "*", "task" } }, null)).ok.agent;
    try std.testing.expect(every.tools.offers("write") and every.tools.mayStart("general"));
}

test "M3b R1, R3, R5: what build checks, and an override field by field" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const big: [max_prompt_bytes + 1]u8 = @splat('p');
    const many: [max_tools + 1][]const u8 = @splat("read");
    const allow_rule = [_]@import("../permissions/permissions.zig").Rule{.{ .tool = .read, .action = .allow }};
    const C = struct { Def, []const u8 };
    for ([_]C{
        .{ .{ .name = "Foo", .source = "s", .description = "d" }, bad_name },
        .{ .{ .name = "new", .source = "s" }, no_description },
        .{ .{ .name = "x", .source = "s", .description = "" }, bad_description },
        .{ .{ .name = "x", .source = "s", .description = "d", .mode = "internal" }, bad_mode },
        .{ .{ .name = "x", .source = "s", .description = "d", .prompt = &big }, big_prompt },
        .{ .{ .name = "x", .source = "s", .description = "d", .tools = &many }, many_tools },
        .{ .{ .name = "x", .source = "s", .description = "d", .rules = &allow_rule }, allow_rule_text },
        .{ .{ .name = "x", .source = "s", .description = "d", .steps = 0 }, bad_steps },
        .{ .{ .name = "x", .source = "s", .description = "d", .steps = 10_001 }, bad_steps },
        .{ .{ .name = "x", .source = "s", .description = "d", .tools = &.{"Frobnicate"} }, "tool \"Frobnicate\" is not one cx knows" },
        .{ .{ .name = "x", .source = "s", .description = "d", .disable = true }, "disable is only for title" },
    }) |c| {
        errdefer std.debug.print("{s}\n", .{c[1]});
        try std.testing.expectEqualStrings(c[1], (try build(a, c[0], null)).bad);
    }
    const desc_1024: [max_description_chars]u8 = @splat('d');
    const ok = (try build(a, .{ .name = "x", .source = "s", .description = "a\tb\nc", .model = "inherit", .steps = 10_000, .prompt = &desc_1024 }, null)).ok.agent;
    try std.testing.expectEqualStrings("a b c", ok.description);
    try std.testing.expectEqual(null, ok.model);
    try std.testing.expectEqual(@as(?u32, 10_000), ok.steps);
    try std.testing.expectEqual(Mode.subagent, ok.mode);
    try std.testing.expect(ok.tools.all);
    _ = (try build(a, .{ .name = "x", .source = "s", .description = &desc_1024 }, null)).ok;
    // An override keeps what it does not set; `tools` and `permissions` replace whole lists.
    const plan = (try build(a, .{ .name = "plan", .source = "~/.cx/agents/plan.md", .tools = &.{ "read", "Task(general)" }, .prompt = "" }, builtins[1])).ok.agent;
    try std.testing.expectEqualStrings(builtins[1].description, plan.description);
    try std.testing.expectEqualStrings(builtins[1].prompt, plan.prompt);
    try std.testing.expectEqual(@as(usize, 3), plan.rules.len);
    try std.testing.expect(plan.tools.mayStart("general") and !plan.tools.mayStart("explore") and !plan.tools.offers("grep"));
    try std.testing.expectEqualStrings("~/.cx/agents/plan.md", plan.source);
    try std.testing.expectEqualStrings("built-in", plan.overrides.?);
}
