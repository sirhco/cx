//! The `task` tool (M3b R14–R16, R18): its schema and description, the checks of a call's
//! arguments, and the texts the parent's model gets. `runner.zig` prepares and runs the child.
const std = @import("std");
const shared = @import("../shared/shared.zig");
const tools = @import("../tools/tools.zig");
const defs = @import("defs.zig");
const discover = @import("discover.zig");
const chat = shared.chat;

pub const name = "task";
/// R15.
pub const max_description_bytes = 100;
pub const max_prompt_bytes = 64 * 1024;
pub const max_shown_name_bytes = 64;

pub const no_final_text = "the agent ended without a final message";
pub const too_many_text = std.fmt.comptimePrint("not run: more than {d} tasks in this turn; do the rest yourself or in the next turn", .{defs.max_tasks_per_turn});
pub const description_text = "description must be 1 to 100 bytes after trimming";
pub const prompt_text = "prompt must not be blank or over 64 KiB";
/// A call whose id an earlier task call of the same reply has: ids name the prepared calls (C1 R27).
pub const same_id_text = "not run: another task call in this reply has the same call id";
const invalid_text = "invalid arguments: description, prompt and agent must be strings";
const too_large_text = std.fmt.comptimePrint("invalid arguments: larger than {d} bytes", .{tools.max_args_bytes});
const no_spawner_text = "task cannot start an agent in this turn";

const schema_json =
    \\{"type":"object","properties":{"description":{"type":"string","description":"What the task is about, in 3-5 words"},"prompt":{"type":"string","description":"The whole task for the agent. It sees nothing of this conversation, so say everything it needs."},"agent":{"type":"string","description":"The agent that runs the task: one of the names listed in this tool's description"},"task_id":{"type":"string","description":"The task_id of an earlier task of the same agent, to continue it with this prompt"},"worktree":{"type":"boolean","description":"Run the task in a new git worktree (default false)"}},"required":["description","prompt","agent"],"additionalProperties":false}
;

const intro = std.fmt.comptimePrint(
    \\Starts an agent on a task of its own. The agent works in a session of its own, with its own tools, and sees nothing of this conversation but the prompt; it gives back one result. Several task calls in one reply run in parallel (at most {d} at once): start independent tasks together. Each call's result is:
    \\task_id: <id>
    \\agent: <name>
    \\status: done | cancelled | step limit | failed
    \\error: <reason> (only when failed)
    \\
    \\<the agent's final message>
    \\Give task_id with the same agent to continue that task with a new prompt.
    \\Agents:
, .{defs.max_children});

/// R14: the tool, its description fixed for the conversation: one line per agent of mode
/// `subagent` or `all` that is not hidden, in the set's order. In `arena`.
pub fn tool(arena: std.mem.Allocator, set: *const discover.Set) error{OutOfMemory}!tools.Tool {
    var d: std.ArrayList(u8) = .empty;
    try d.appendSlice(arena, intro);
    for (set.agents) |*x| if (runsAsTask(x)) try d.print(arena, "\n- {s}: {s}", .{ x.name, x.description });
    return .{ .name = name, .description = d.items, .schema_json = schema_json, .effect = .meta, .run = run };
}

fn run(ctx: *tools.Context, _: std.json.Value) anyerror!tools.Output {
    const s = ctx.spawner orelse return .{ .text = no_spawner_text, .status = .failed };
    return s.run(ctx);
}

fn runsAsTask(x: *const defs.Agent) bool {
    return !x.hidden and (x.mode == .subagent or x.mode == .all);
}

/// R15: the agents `parent` may start, in the set's order.
pub fn startable(a: std.mem.Allocator, set: *const discover.Set, parent: *const defs.Agent) error{OutOfMemory}![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (set.agents) |*x| if (runsAsTask(x) and parent.tools.mayStart(x.name)) try out.append(a, x.name);
    return out.items;
}

pub const Args = struct {
    description: []const u8,
    prompt: []const u8,
    agent: []const u8,
    task_id: ?[]const u8 = null,
    worktree: bool = false,
};

pub const Checked = union(enum) {
    /// `args.description` is cleaned and trimmed.
    ok: struct { args: Args, child: *const defs.Agent },
    refused: []const u8,
};

/// R15: the call's arguments and its agent, or the text of its failed result. In `a`.
pub fn check(a: std.mem.Allocator, args_json: []const u8, set: *const discover.Set, parent: *const defs.Agent) error{OutOfMemory}!Checked {
    // The registry would refuse these before `run`: refused here, they never take a ticket.
    if (args_json.len > tools.max_args_bytes) return .{ .refused = too_large_text };
    var args = std.json.parseFromSliceLeaky(Args, a, args_json, .{ .ignore_unknown_fields = true }) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .refused = invalid_text },
    };
    args.description = try cleanDescription(a, args.description);
    if (args.description.len == 0 or args.description.len > max_description_bytes) return .{ .refused = description_text };
    if (chat.isBlank(args.prompt) or args.prompt.len > max_prompt_bytes) return .{ .refused = prompt_text };
    const names = try namesText(a, set, parent);
    const shown = try shownName(a, args.agent);
    const child = set.get(args.agent) orelse
        return .{ .refused = try std.fmt.allocPrint(a, "no agent named \"{s}\"; available: {s}", .{ shown, names }) };
    if (!runsAsTask(child))
        return .{ .refused = try std.fmt.allocPrint(a, "agent \"{s}\" cannot run as a task; available: {s}", .{ shown, names }) };
    if (!parent.tools.mayStart(child.name))
        return .{ .refused = try std.fmt.allocPrint(a, "agent {s} may not start agent \"{s}\"; available: {s}", .{ parent.name, shown, names }) };
    return .{ .ok = .{ .args = args, .child = child } };
}

fn namesText(a: std.mem.Allocator, set: *const discover.Set, parent: *const defs.Agent) error{OutOfMemory}![]const u8 {
    const list = try startable(a, set, parent);
    return if (list.len == 0) "none" else std.mem.join(a, ", ", list);
}

/// R15: control characters become spaces; then what `sanitize.line` takes out; then trimmed.
fn cleanDescription(a: std.mem.Allocator, raw: []const u8) error{OutOfMemory}![]const u8 {
    const spaced = try a.dupe(u8, raw);
    for (spaced) |*c| if (c.* < 0x20 or c.* == 0x7f) {
        c.* = ' ';
    };
    return std.mem.trim(u8, try shared.sanitize.line(a, spaced), " ");
}

/// R15: a name the model gave, as cx shows it: cleaned, at most 64 bytes, whole characters.
pub fn shownName(a: std.mem.Allocator, raw: []const u8) error{OutOfMemory}![]const u8 {
    const clean = try shared.sanitize.line(a, raw);
    var n = @min(clean.len, max_shown_name_bytes);
    while (n > 0 and n < clean.len and clean[n] & 0xC0 == 0x80) n -= 1;
    return clean[0..n];
}

/// R16.
pub const Status = enum {
    done,
    cancelled,
    step_limit,
    failed,

    pub fn text(s: Status) []const u8 {
        return switch (s) {
            .done => "done",
            .cancelled => "cancelled",
            .step_limit => "step limit",
            .failed => "failed",
        };
    }

    pub fn toolStatus(s: Status) chat.ToolStatus {
        return switch (s) {
            .done, .step_limit => .ok,
            .failed => .failed,
            .cancelled => .cancelled,
        };
    }
};

/// R16: what the parent's model gets. `err`: for `failed`, redacted already. `head`: more lines
/// before the blank one, each ending in `\n` (M3b R32: the worktree's). `final`: the child's last
/// text; blank: `no_final_text`.
pub fn resultText(a: std.mem.Allocator, id: []const u8, agent: []const u8, status: Status, err: []const u8, head: []const u8, final: []const u8) error{OutOfMemory}![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.print(a, "task_id: {s}\nagent: {s}\nstatus: {s}\n", .{ id, agent, status.text() });
    if (status == .failed) try out.print(a, "error: {s}\n", .{err});
    try out.appendSlice(a, head);
    try out.print(a, "\n{s}", .{if (chat.isBlank(final)) no_final_text else final});
    return out.items;
}

/// R18: the id shown only when it is 20 lowercase hex characters.
fn shownId(id: []const u8) []const u8 {
    if (id.len != 20) return "<invalid id>";
    for (id) |c| switch (c) {
        '0'...'9', 'a'...'f' => {},
        else => return "<invalid id>",
    };
    return id;
}

/// R18: `valid`: the ids of the agent's tasks in this session, newest first, at most 20.
pub fn notATaskText(a: std.mem.Allocator, id: []const u8, agent: []const u8, valid: []const []const u8) error{OutOfMemory}![]const u8 {
    const list = if (valid.len == 0) "none" else try std.mem.join(a, ", ", valid);
    return std.fmt.allocPrint(a, "task_id {s} is not a task of agent {s} in this session; valid: {s}", .{ shownId(id), agent, list });
}

pub fn runningText(a: std.mem.Allocator, id: []const u8) error{OutOfMemory}![]const u8 {
    return std.fmt.allocPrint(a, "task {s} is still running", .{shownId(id)});
}

const T = std.testing;
const repeat = @import("fuzz_seed").repeat;

fn checked(set: *const discover.Set, parent: []const u8, json: []const u8) ![]const u8 {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const got = try check(arena.allocator(), json, set, set.get(parent).?);
    const text = switch (got) {
        .ok => |o| try std.fmt.allocPrint(arena.allocator(), "ok {s} [{s}]", .{ o.child.name, o.args.description }),
        .refused => |r| r,
    };
    return T.allocator.dupe(u8, text);
}

fn expectChecked(set: *const discover.Set, parent: []const u8, json: []const u8, want: []const u8) !void {
    const got = try checked(set, parent, json);
    defer T.allocator.free(got);
    try T.expectEqualStrings(want, got);
}

test "M3b R14: the description lists the agents a task can run, in order; the schema" {
    var set = discover.Set.builtinsOnly(T.allocator);
    defer set.deinit();
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const t = try tool(arena.allocator(), &set);
    try T.expectEqualStrings("task", t.name);
    try T.expect(std.mem.endsWith(u8, t.description, "Agents:\n- explore: Searches the codebase fast and reports paths and line numbers\n- general: Researches and makes changes in several steps on its own"));
    try T.expect(std.mem.indexOf(u8, t.description, "- plan:") == null and std.mem.indexOf(u8, t.description, "- title:") == null);
    try T.expect(std.mem.indexOf(u8, t.description, "in parallel") != null);
    try T.expect(std.mem.indexOf(u8, t.description, "status: done | cancelled | step limit | failed") != null);
    const schema = try std.json.parseFromSliceLeaky(std.json.Value, arena.allocator(), t.schema_json, .{});
    const props = schema.object.get("properties").?.object;
    for ([_][]const u8{ "description", "prompt", "agent", "task_id", "worktree" }) |k| try T.expect(props.get(k) != null);
    try T.expectEqual(@import("../permissions/permissions.zig").Effect.meta, t.effect);
}

test "M3b R15: what may start, and each refusal" {
    var set = discover.Set.builtinsOnly(T.allocator);
    defer set.deinit();
    const names = "available: explore, general";
    try expectChecked(&set, "build", "{\"description\":\"  Find\\tauth code \",\"prompt\":\"Look\",\"agent\":\"explore\"}", "ok explore [Find auth code]");
    try expectChecked(&set, "build", "{\"description\":\"\",\"prompt\":\"Look\",\"agent\":\"explore\"}", description_text);
    try expectChecked(&set, "build", "{\"description\":\" \\n \",\"prompt\":\"Look\",\"agent\":\"explore\"}", description_text);
    try expectChecked(&set, "build", "{\"description\":\"" ++ repeat("x", 101) ++ "\",\"prompt\":\"Look\",\"agent\":\"explore\"}", description_text);
    try expectChecked(&set, "build", "{\"description\":\"" ++ repeat("x", 100) ++ "\",\"prompt\":\"Look\",\"agent\":\"explore\"}", "ok explore [" ++ repeat("x", 100) ++ "]");
    try expectChecked(&set, "build", "{\"description\":\"d\",\"prompt\":\" \\n\",\"agent\":\"explore\"}", prompt_text);
    // M3b R32: the runner makes the worktree; the checks let it through.
    try expectChecked(&set, "build", "{\"description\":\"d\",\"prompt\":\"Look\",\"agent\":\"explore\",\"worktree\":true}", "ok explore [d]");
    try expectChecked(&set, "build", "{\"description\":\"d\",\"prompt\":\"Look\",\"agent\":\"no\\npe\"}", "no agent named \"no pe\"; " ++ names);
    try expectChecked(&set, "build", "{\"description\":\"d\",\"prompt\":\"Look\",\"agent\":\"plan\"}", "agent \"plan\" cannot run as a task; " ++ names);
    try expectChecked(&set, "build", "{\"description\":\"d\",\"prompt\":\"Look\",\"agent\":\"title\"}", "agent \"title\" cannot run as a task; " ++ names);
    try expectChecked(&set, "plan", "{\"description\":\"d\",\"prompt\":\"Look\",\"agent\":\"general\"}", "agent plan may not start agent \"general\"; available: explore");
    try expectChecked(&set, "plan", "{\"description\":\"d\",\"prompt\":\"Look\",\"agent\":\"explore\"}", "ok explore [d]");
    try expectChecked(&set, "build", "{\"description\":\"d\",\"agent\":\"explore\"}", "invalid arguments: description, prompt and agent must be strings");
    try expectChecked(&set, "build", "[1]", "invalid arguments: description, prompt and agent must be strings");
    // A long name is cut to 64 bytes in the refusal.
    try expectChecked(&set, "build", "{\"description\":\"d\",\"prompt\":\"Look\",\"agent\":\"" ++ repeat("a", 100) ++ "\"}", "no agent named \"" ++ repeat("a", 64) ++ "\"; " ++ names);
}

test "M3b R15, R22: arguments the registry would refuse are refused before any check" {
    var set = discover.Set.builtinsOnly(T.allocator);
    defer set.deinit();
    const big = try T.allocator.alloc(u8, tools.max_args_bytes + 1);
    defer T.allocator.free(big);
    @memset(big, ' ');
    try expectChecked(&set, "build", big, "invalid arguments: larger than 8388608 bytes");
}

test "M3b R15: a prompt over 64 KiB is refused, at 64 KiB it is not" {
    var set = discover.Set.builtinsOnly(T.allocator);
    defer set.deinit();
    for ([_]usize{ max_prompt_bytes, max_prompt_bytes + 1 }) |n| {
        const prompt = try T.allocator.alloc(u8, n);
        defer T.allocator.free(prompt);
        @memset(prompt, 'p');
        const json = try std.fmt.allocPrint(T.allocator, "{{\"description\":\"d\",\"prompt\":\"{s}\",\"agent\":\"explore\"}}", .{prompt});
        defer T.allocator.free(json);
        try expectChecked(&set, "build", json, if (n == max_prompt_bytes) "ok explore [d]" else prompt_text);
    }
}

test "M3b R15: no agent can be started: none" {
    var set = discover.Set.builtinsOnly(T.allocator);
    defer set.deinit();
    const lone: defs.Agent = .{ .name = "lone", .mode = .primary, .tools = .{ .tasks = .{ .only = &.{"nobody"} } } };
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    try T.expectEqual(@as(usize, 0), (try startable(arena.allocator(), &set, &lone)).len);
    const got = try check(arena.allocator(), "{\"description\":\"d\",\"prompt\":\"p\",\"agent\":\"explore\"}", &set, &lone);
    try T.expectEqualStrings("agent lone may not start agent \"explore\"; available: none", got.refused);
}

test "M3b R16: the result for each status" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const id = "0123456789abcdef0123";
    try T.expectEqualStrings("task_id: " ++ id ++ "\nagent: explore\nstatus: done\n\nFound it.", try resultText(a, id, "explore", .done, "", "", "Found it."));
    try T.expectEqualStrings("task_id: " ++ id ++ "\nagent: explore\nstatus: step limit\n\n" ++ no_final_text, try resultText(a, id, "explore", .step_limit, "", "", ""));
    try T.expectEqualStrings("task_id: " ++ id ++ "\nagent: explore\nstatus: failed\nerror: HTTP 500\n\n" ++ no_final_text, try resultText(a, id, "explore", .failed, "HTTP 500", "", " \n"));
    try T.expectEqualStrings("task_id: " ++ id ++ "\nagent: explore\nstatus: cancelled\n\npartial", try resultText(a, id, "explore", .cancelled, "", "", "partial"));
    // M3b R32: the worktree's lines come before the blank line.
    try T.expectEqualStrings("task_id: " ++ id ++ "\nagent: explore\nstatus: failed\nerror: x\nworktree: /p/.worktrees/w\n\n" ++ no_final_text, try resultText(a, id, "explore", .failed, "x", "worktree: /p/.worktrees/w\n", ""));
    try T.expectEqual(chat.ToolStatus.ok, Status.done.toolStatus());
    try T.expectEqual(chat.ToolStatus.ok, Status.step_limit.toolStatus());
    try T.expectEqual(chat.ToolStatus.failed, Status.failed.toolStatus());
    try T.expectEqual(chat.ToolStatus.cancelled, Status.cancelled.toolStatus());
}

test "M3b R18: the task_id texts echo only a well-formed id" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const id = "0123456789abcdef0123";
    try T.expectEqualStrings("task_id " ++ id ++ " is not a task of agent explore in this session; valid: none", try notATaskText(a, id, "explore", &.{}));
    try T.expectEqualStrings("task_id <invalid id> is not a task of agent explore in this session; valid: a, b", try notATaskText(a, "../x\x1b", "explore", &.{ "a", "b" }));
    try T.expectEqualStrings("task " ++ id ++ " is still running", try runningText(a, id));
}

test "fuzz: task_args" {
    try std.testing.fuzz({}, struct {
        fn one(_: void, smith: *std.testing.Smith) !void {
            var buf: [4096]u8 = undefined;
            const bytes = buf[0..smith.slice(&buf)];
            var set = discover.Set.builtinsOnly(std.testing.allocator);
            defer set.deinit();
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            switch (try check(arena.allocator(), bytes, &set, &defs.builtins[0])) {
                .refused => |why| try std.testing.expect(why.len > 0),
                .ok => |o| {
                    const d = o.args.description;
                    try std.testing.expect(d.len >= 1 and d.len <= max_description_bytes);
                    for (d) |c| try std.testing.expect(c >= 0x20 and c != 0x7f);
                    try std.testing.expect(!chat.isBlank(o.args.prompt) and o.args.prompt.len <= max_prompt_bytes);
                    try std.testing.expect(o.child.mode == .subagent or o.child.mode == .all);
                },
            }
        }
    }.one, .{ .corpus = &.{@import("fuzz_seed").slice("{\"description\":\"Find auth\",\"prompt\":\"Look for the login code.\",\"agent\":\"explore\",\"task_id\":\"0123456789abcdef0123\"}")} });
}

test "M3b R14: the intro's cap is max_children, and reads as before for 4" {
    try std.testing.expectEqual(4, defs.max_children);
    try std.testing.expectEqualStrings(
        \\Starts an agent on a task of its own. The agent works in a session of its own, with its own tools, and sees nothing of this conversation but the prompt; it gives back one result. Several task calls in one reply run in parallel (at most 4 at once): start independent tasks together. Each call's result is:
        \\task_id: <id>
        \\agent: <name>
        \\status: done | cancelled | step limit | failed
        \\error: <reason> (only when failed)
        \\
        \\<the agent's final message>
        \\Give task_id with the same agent to continue that task with a new prompt.
        \\Agents:
    , intro);
}
