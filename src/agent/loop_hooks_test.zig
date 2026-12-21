//! Hooks in turns (M2c R15–R24) and the skills index (R28), with real /bin/sh hooks.
const std = @import("std");
const shared = @import("../shared/shared.zig");
const tools = @import("../tools/tools.zig");
const hooks = @import("../hooks/hooks.zig");
const skills = @import("../skills/skills.zig");
const loop = @import("loop.zig");
const compact = @import("compact.zig");
const test_loop = @import("test_loop.zig");
const hooks_glue = @import("hooks_glue.zig");
const chat = shared.chat;
const LoopHarness = test_loop.LoopHarness;
const runTurn = loop.runTurn;

fn has(hay: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, hay, needle) != null;
}

fn expectHas(hay: []const u8, needle: []const u8) !void {
    if (has(hay, needle)) return;
    std.debug.print("missing: {s}\nin: {s}\n", .{ needle, hay });
    return error.Missing;
}

fn expectLacks(hay: []const u8, needle: []const u8) !void {
    if (!has(hay, needle)) return;
    std.debug.print("present: {s}\nin: {s}\n", .{ needle, hay });
    return error.Present;
}

const ok3 = "{\"text\":\"ok\"}\n{\"text\":\"ok\"}\n{\"text\":\"ok\"}\n";

test "M2c R16: SessionStart fires once per session, before UserPromptSubmit, with its source" {
    const h = try LoopHarness.init(ok3, 10, &.{});
    defer h.deinit();
    try h.addHook(.SessionStart, "", "printf 'S\\n' >> order; cat > start.json\n", false);
    try h.addHook(.UserPromptSubmit, "", "printf 'U\\n' >> order\n", false);
    _ = try runTurn(h.turn(), "one");
    _ = try runTurn(h.turn(), "two");
    try std.testing.expectEqualStrings("S\nU\nU\n", try h.repoFile("order"));
    const start = try h.repoFile("start.json");
    try expectHas(start, "\"hook_event_name\":\"SessionStart\"");
    try expectHas(start, "\"source\":\"startup\"");
    // R13's common fields, as the hook got them.
    const a = h.history_arena.allocator();
    try expectHas(start, try std.fmt.allocPrint(a, "\"session_id\":\"{s}\"", .{h.sess.id}));
    try expectHas(start, try std.fmt.allocPrint(a, "\"cwd\":\"{s}\"", .{h.root}));
    try expectHas(start, try std.fmt.allocPrint(a, "\"transcript_path\":\"{s}\"", .{try std.fs.path.join(a, &.{ h.sess.dir_path, "log.jsonl" })}));
    try expectHas(start, "\"permission_mode\":\"ask\"");
    // The UI's `/resume` and `cx -c` give the conversation a session of its own.
    h.hook_session = .{ .source = .@"resume" };
    _ = try runTurn(h.turn(), "three");
    try std.testing.expectEqualStrings("S\nU\nU\nS\nU\n", try h.repoFile("order"));
    try expectHas(try h.repoFile("start.json"), "\"source\":\"resume\"");
}

test "M2c R16, R22: SessionStart's context is in the first stored message, and what was typed is shown" {
    const h = try LoopHarness.init(ok3, 10, &.{});
    defer h.deinit();
    try h.addHook(.SessionStart, "", "echo 'use tabs'\n", false);
    _ = try runTurn(h.turn(), "go");
    const first = h.history.items[0];
    try std.testing.expect(std.mem.startsWith(u8, first.text, "go\n\n<hook_output event=\"SessionStart\">"));
    try expectHas(first.text, "use tabs");
    try std.testing.expectEqualStrings("go", first.shown.?);
    try expectHas(try h.sessionLog(), "\"shown\":\"go\"");
    try expectHas(try h.readFakeLog(), "\"last_user\":\"go\\n\\n<hook_output event=\\\"SessionStart\\\">");
    try expectHas(h.surface_state.hookLines(), "hook added context (");
    _ = try runTurn(h.turn(), "again");
    const second = h.history.items[h.history.items.len - 2];
    try std.testing.expectEqualStrings("again", second.text);
    try std.testing.expectEqual(null, second.shown);
    try h.expectReplayable();
}

test "M2c R22: a message typed as //x keeps its typed form when a hook adds context" {
    const h = try LoopHarness.init(ok3, 10, &.{});
    defer h.deinit();
    try h.addHook(.SessionStart, "", "echo 'use tabs'\n", false);
    // The UI's `commands.message` made the text `/x` of the typed `//x`.
    _ = try loop.runTurnShown(h.turn(), "/x", null);
    const first = h.history.items[0];
    try std.testing.expect(std.mem.startsWith(u8, first.text, "/x\n\n<hook_output event=\"SessionStart\">"));
    try std.testing.expectEqualStrings("//x", first.shown.?);
    // A caller's own `shown` wins.
    try h.addHook(.UserPromptSubmit, "", "echo 'more'\n", false);
    _ = try loop.runTurnShown(h.turn(), "skill text", "/review fix it");
    try std.testing.expectEqualStrings("/review fix it", h.history.items[h.history.items.len - 2].shown.?);
}

test "M2c R17: a blocked message stores and sends nothing, and SessionStart's context waits for the next" {
    const h = try LoopHarness.init(ok3, 10, &.{});
    defer h.deinit();
    try h.addHook(.SessionStart, "", "printf 'S\\n' >> order; echo 'house rules'\n", false);
    try h.addHook(.UserPromptSubmit, "", "if grep -q secret-word; then echo 'no secrets' >&2; exit 2; fi; exit 0\n", false);
    const r = try runTurn(h.turn(), "tell secret-word");
    try std.testing.expectEqual(loop.TurnResult.Status.blocked, r.status);
    try std.testing.expectEqual(@as(usize, 0), h.history.items.len);
    try std.testing.expectEqualStrings("", try h.sessionLog());
    try std.testing.expectError(error.FileNotFound, h.readFakeLog());
    try std.testing.expect(std.mem.startsWith(u8, h.surface_state.notice(), "blocked by hook: no secrets"));
    const next = try runTurn(h.turn(), "fine");
    try std.testing.expectEqual(loop.TurnResult.Status.done, next.status);
    try std.testing.expectEqualStrings("S\n", try h.repoFile("order"));
    try expectHas(h.history.items[0].text, "house rules");
    try std.testing.expectEqualStrings("fine", h.history.items[0].shown.?);
}

test "M2c R15, R17: continue:false blocks a message with its stopReason; SessionStart's is ignored; systemMessage is shown" {
    const h = try LoopHarness.init(ok3, 10, &.{});
    defer h.deinit();
    try h.addHook(.SessionStart, "", "printf '{\"continue\":false,\"systemMessage\":\"hello there\"}'\n", false);
    try h.addHook(.UserPromptSubmit, "", "printf '{\"continue\":false,\"stopReason\":\"not now\"}'\n", false);
    const r = try runTurn(h.turn(), "go");
    try std.testing.expectEqual(loop.TurnResult.Status.blocked, r.status);
    try std.testing.expectEqualStrings("blocked by hook: not now", h.surface_state.notice());
    const lines = h.surface_state.hookLines();
    try expectHas(lines, "hook SessionStart: continue: false is ignored for SessionStart");
    try expectHas(lines, "hook: hello there");
    try std.testing.expectEqualStrings("", try h.sessionLog());
}

test "M2c R21: a Stop block goes on with its reason as feedback, at most 3 times" {
    const h = try LoopHarness.init("{\"text\":\"a\"}\n{\"text\":\"b\"}\n{\"text\":\"c\"}\n{\"text\":\"d\"}\n", 10, &.{});
    defer h.deinit();
    try h.addHook(.Stop, "", "cat >> stops.jsonl; echo >> stops.jsonl; echo 'keep going' >&2; exit 2\n", false);
    const r = try runTurn(h.turn(), "go");
    try std.testing.expectEqual(loop.TurnResult.Status.done, r.status);
    try std.testing.expectEqual(@as(u32, 4), r.steps);
    const stops = try h.repoFile("stops.jsonl");
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, stops, "\"stop_hook_active\":false"));
    try std.testing.expectEqual(@as(usize, 3), std.mem.count(u8, stops, "\"stop_hook_active\":true"));
    var feedback: usize = 0;
    for (h.history.items) |m| if (m.role == .user and m.shown != null and m.shown.?.len == 0) {
        feedback += 1;
        try std.testing.expect(std.mem.startsWith(u8, m.text, "<hook_output event=\"Stop\">"));
        try expectHas(m.text, "keep going");
    };
    try std.testing.expectEqual(@as(usize, 3), feedback);
    try expectHas(h.surface_state.hookLines(), "hook Stop: the turn continued 3 times after Stop; this block is ignored");
    try expectHas(try h.readFakeLog(), "\"last_user\":\"<hook_output event=\\\"Stop\\\">");
    try h.expectReplayable();
}

test "M2c R21: a Stop block on the last allowed step stores no feedback" {
    const h = try LoopHarness.init("{\"text\":\"a\"}\n{\"text\":\"never\"}\n", 1, &.{});
    defer h.deinit();
    try h.addHook(.Stop, "", "cat >> stops.jsonl; echo 'keep going' >&2; exit 2\n", false);
    const r = try runTurn(h.turn(), "go");
    try std.testing.expectEqual(loop.TurnResult.Status.done, r.status);
    try std.testing.expectEqual(@as(u32, 1), r.steps);
    // Stop fired, and its block was not stored: the history ends with the model's reply.
    _ = try h.repoFile("stops.jsonl");
    const last = h.history.items[h.history.items.len - 1];
    try std.testing.expectEqual(chat.Role.assistant, last.role);
    try std.testing.expectEqualStrings("a", last.text);
    for (h.history.items) |m| try std.testing.expect(!(m.role == .user and m.shown != null and m.shown.?.len == 0));
    try expectHas(h.surface_state.hookLines(), "hook Stop: no step is left; this block is ignored");
    try h.expectReplayable();
}

const usage = ",\"usage\":{\"input_tokens\":25000,\"output_tokens\":10}";

test "M2c R20: PreCompact fires before an automatic compaction, with trigger auto and no focus" {
    const h = try LoopHarness.init(
        "{\"text\":\"A\"" ++ usage ++ "}\n" ++
            "{\"text\":\"B\"" ++ usage ++ "}\n" ++
            "{\"text\":\"S\",\"usage\":{\"input_tokens\":100,\"output_tokens\":20}}\n" ++
            "{\"text\":\"C\"}\n",
        10,
        &.{},
    );
    defer h.deinit();
    h.cfg.compaction.max_tokens = 20_000;
    try h.addHook(.PreCompact, "", "cat > pc.json\n", false);
    for ([_][]const u8{ "one", "two", "three" }) |text| _ = try runTurn(h.turn(), text);
    try std.testing.expectEqual(@as(u32, 1), h.surface_state.compacted);
    const pc = try h.repoFile("pc.json");
    try expectHas(pc, "\"trigger\":\"auto\"");
    try expectHas(pc, "\"custom_instructions\":\"\"");
}

test "M2c R20: /compact fires PreCompact with its focus, and a failing or blocking hook still compacts" {
    const h = try LoopHarness.init("{\"text\":\"A\"}\n{\"text\":\"B\"}\n{\"text\":\"C\"}\n{\"text\":\"S\"}\n", 10, &.{});
    defer h.deinit();
    h.cfg.compaction.auto = false;
    try h.addHook(.PreCompact, "", "cat > pc.json; exit 1\n", false);
    // Blocks, as exit 2 and as `continue: false`: neither stops a compaction (R15, R20).
    try h.addHook(.PreCompact, "", "cat > /dev/null; echo 'not now' >&2; exit 2\n", false);
    try h.addHook(.PreCompact, "", "cat > /dev/null; printf '{\"continue\":false,\"stopReason\":\"no\"}'\n", false);
    for ([_][]const u8{ "one", "two", "three" }) |text| _ = try runTurn(h.turn(), text);
    const r = try compact.compactNow(h.turn(), "keep the API");
    try std.testing.expectEqual(loop.TurnResult.Status.done, r.status);
    try std.testing.expectEqual(@as(u32, 1), r.compactions);
    try std.testing.expectEqual(@as(u32, 1), h.surface_state.compacted);
    const pc = try h.repoFile("pc.json");
    try expectHas(pc, "\"trigger\":\"manual\"");
    try expectHas(pc, "\"custom_instructions\":\"keep the API\"");
    const lines = h.surface_state.hookLines();
    try expectHas(lines, "hook PreCompact (test-user): exit code 1");
    try expectHas(lines, "hook PreCompact: continue: false is ignored for PreCompact");
}

test "M2c R20: PreCompact does not fire when there is nothing to compact" {
    const h = try LoopHarness.init("", 10, &.{});
    defer h.deinit();
    try h.addHook(.PreCompact, "", "touch fired\n", false);
    const r = try compact.compactNow(h.turn(), "");
    try std.testing.expectEqual(@as(u32, 0), r.compactions);
    try std.testing.expectEqualStrings(compact.nothing_text, h.surface_state.notice());
    try std.testing.expectError(error.FileNotFound, h.repoFile("fired"));
}

fn nowMs() i64 {
    return std.Io.Timestamp.now(std.testing.io, .awake).toMilliseconds();
}

test "M2c R23: Notification fires when a permission question waits, and the question does not wait for it" {
    const h = try LoopHarness.init(
        "{\"tool_calls\":[{\"name\":\"shell\",\"args\":{\"command\":\"touch a\"}}]}\n{\"text\":\"ok\"}\n",
        10,
        &.{tools.shell_tool.tool},
    );
    defer h.deinit();
    try h.addHook(.Notification, "", "cat > note.json; sleep 5\n", false);
    h.surface_state.decision = .deny;
    h.surface_state.ask_delay_ms = 500;
    const t0 = nowMs();
    const r = try runTurn(h.turn(), "go");
    try std.testing.expectEqual(loop.TurnResult.Status.done, r.status);
    try std.testing.expectEqual(@as(u32, 1), h.surface_state.asks);
    // The hook sleeps 5 s; the turn waited only for the answer.
    try std.testing.expect(nowMs() - t0 < 4000);
    const note = try h.repoFile("note.json");
    try expectHas(note, "\"hook_event_name\":\"Notification\"");
    try expectHas(note, "\"message\":\"cx needs your permission to use shell\"");
}

test "M2c R23: a headless run, where nobody can be asked, fires no Notification" {
    const h = try LoopHarness.init(
        "{\"tool_calls\":[{\"name\":\"shell\",\"args\":{\"command\":\"touch a\"}}]}\n{\"text\":\"ok\"}\n",
        10,
        &.{tools.shell_tool.tool},
    );
    defer h.deinit();
    try h.addHook(.Notification, "", "touch noted\n", false);
    // As `cx ask` without `--yes`.
    h.surface_state.interactive = false;
    h.surface_state.decision = .deny_noninteractive;
    const r = try runTurn(h.turn(), "go");
    try std.testing.expectEqual(loop.TurnResult.Status.denied_noninteractive, r.status);
    try std.testing.expectError(error.FileNotFound, h.repoFile("noted"));
}

test "M2c R23: Notification fires for the question tool with the question's first line" {
    const h = try LoopHarness.init(
        "{\"tool_calls\":[{\"name\":\"question\",\"args\":{\"question\":\"Which one?\\nA or B\",\"options\":[\"A\",\"B\"]}}]}\n{\"text\":\"ok\"}\n",
        10,
        &tools.meta_tools.list,
    );
    defer h.deinit();
    try h.addHook(.Notification, "", "cat > note.json\n", false);
    const Answer = struct {
        fn ask(_: *anyopaque, _: []const u8, _: []const []const u8) anyerror![]const u8 {
            std.testing.io.sleep(.fromMilliseconds(500), .awake) catch {};
            return "A";
        }
    };
    var dummy: u8 = 0;
    h.surface_state.asker = .{ .ctx = &dummy, .askFn = Answer.ask };
    const r = try runTurn(h.turn(), "go");
    try std.testing.expectEqual(loop.TurnResult.Status.done, r.status);
    try expectHas(try h.repoFile("note.json"), "\"message\":\"Which one?\"");
    try expectHas(try h.sessionLog(), "\"content\":\"A\"");
}

test "M3c R11: with hooks active, the question tool's asker keeps the surface's free_text" {
    const h = try LoopHarness.init(ok3, 10, &.{});
    defer h.deinit();
    try h.addHook(.Notification, "", "true\n", false);
    const Never = struct {
        fn ask(_: *anyopaque, _: []const u8, _: []const []const u8) anyerror![]const u8 {
            return "";
        }
    };
    var dummy: u8 = 0;
    h.surface_state.asker = .{ .ctx = &dummy, .askFn = Never.ask, .free_text = false };
    const t = h.turn();
    try std.testing.expect(hooks_glue.active(t));
    try std.testing.expect(!hooks_glue.asker(t).?.free_text);
    h.surface_state.asker.?.free_text = true;
    try std.testing.expect(hooks_glue.asker(h.turn()).?.free_text);
}

test "M2c R14, R24: hooks that fail or crash never fail a turn" {
    const h = try LoopHarness.init(ok3, 10, &.{});
    defer h.deinit();
    try h.addHook(.SessionStart, "", "exit 3\n", false);
    // `kill -9 $$` kills the shell that runs the script. Whether that shell is the hook's own
    // process depends on whether `/bin/sh -c "/bin/sh <script>"` execs its one command (bash,
    // the macOS /bin/sh, and dash do; POSIX does not require it). When it does not, the outer
    // shell exits 137 (128 + 9, the POSIX convention). Either line says the hook was killed;
    // Task 5 tests "killed by signal" itself with `kill -9 $$` as the command.
    try h.addHook(.UserPromptSubmit, "", "kill -9 $$\n", false);
    try h.addHook(.Stop, "", "/nonexistent/hook-binary\n", false);
    const r = try runTurn(h.turn(), "go");
    try std.testing.expectEqual(loop.TurnResult.Status.done, r.status);
    try std.testing.expectEqualStrings("ok", h.history.items[h.history.items.len - 1].text);
    const lines = h.surface_state.hookLines();
    try expectHas(lines, "hook SessionStart (test-user): exit code 3");
    try std.testing.expect(has(lines, "hook UserPromptSubmit (test-user): killed by signal") or
        has(lines, "hook UserPromptSubmit (test-user): exit code 137"));
    try expectHas(lines, "hook Stop (test-user): exit code 127");
}

test "M2c R24: a resumed conversation runs no hook until its next turn" {
    const h = try LoopHarness.init(ok3, 10, &.{});
    defer h.deinit();
    try h.addHook(.SessionStart, "", "printf 'S\\n' >> order\n", false);
    _ = try runTurn(h.turn(), "one");
    // What `Conversation.load` does: replay the log. No hook runs.
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const replayed = try @import("../session/session.zig").replay.load(arena.allocator(), try h.sessionLog());
    try std.testing.expectEqual(h.history.items.len, replayed.messages.len);
    try std.testing.expectEqualStrings("S\n", try h.repoFile("order"));
}

test "M2c: what hooks say is redacted before it is shown or stored" {
    const h = try LoopHarness.init(ok3, 10, &.{});
    defer h.deinit();
    try h.env.put("OPENAI_API_KEY", "sk-openai-test-9876");
    try h.addHook(.SessionStart, "", "printf '{\"systemMessage\":\"saw sk-openai-test-9876\",\"hookSpecificOutput\":{\"hookEventName\":\"SessionStart\",\"additionalContext\":\"ctx sk-openai-test-9876\"}}'\n", false);
    _ = try runTurn(h.turn(), "go");
    const log = try h.sessionLog();
    try expectLacks(log, "sk-openai-test-9876");
    try expectHas(log, "ctx [REDACTED]");
    try expectLacks(try h.readFakeLog(), "sk-openai-test-9876");
    try expectLacks(h.surface_state.hookLines(), "sk-openai-test-9876");
    try expectHas(h.surface_state.hookLines(), "hook: saw [REDACTED]");
}

/// The value of `"<key>":` in a line of the fake log.
fn number(line: []const u8, key: []const u8) !usize {
    var buf: [64]u8 = undefined;
    const tag = try std.fmt.bufPrint(&buf, "\"{s}\":", .{key});
    const at = (std.mem.indexOf(u8, line, tag) orelse return error.NoKey) + tag.len;
    var end = at;
    while (end < line.len and std.ascii.isDigit(line[end])) end += 1;
    return std.fmt.parseInt(usize, line[at..end], 10);
}

fn requestLine(h: *LoopHarness, n: usize) ![]const u8 {
    var lines = std.mem.splitScalar(u8, try h.readFakeLog(), '\n');
    var i: usize = 0;
    while (lines.next()) |l| : (i += 1) if (i == n) return l;
    return error.NoSuchRequest;
}

fn writeSkill(h: *LoopHarness, name: []const u8, body: []const u8) !void {
    const a = h.history_arena.allocator();
    try h.tmp.dir.createDirPath(h.io, try std.fmt.allocPrint(a, "home/skills/{s}", .{name}));
    try h.tmp.dir.writeFile(h.io, .{
        .sub_path = try std.fmt.allocPrint(a, "home/skills/{s}/SKILL.md", .{name}),
        .data = try std.fmt.allocPrint(a, "---\nname: {s}\ndescription: Does {s} things\n---\n{s}\n", .{ name, name, body }),
    });
}

test "M2c R28, R29: the skill tool is offered only with a skill, and a new skill shows only in a new set" {
    const h = try LoopHarness.init(ok3 ++ "{\"text\":\"ok\"}\n", 10, &.{tools.skill_tool.tool});
    defer h.deinit();
    const home = try std.fs.path.join(h.history_arena.allocator(), &.{ h.base, "home" });
    _ = try runTurn(h.turn(), "one");
    try expectHas(try requestLine(h, 0), "\"tools\":[]");
    try writeSkill(h, "deploy", "DEPLOY-BODY");
    var first = try skills.find(std.testing.allocator, std.testing.io, home, h.root);
    defer first.deinit();
    h.skills = &first;
    _ = try runTurn(h.turn(), "two");
    const two = try requestLine(h, 1);
    try expectHas(two, "\"tools\":[\"skill\"]");
    // Added mid-session: the conversation keeps its set.
    try writeSkill(h, "release", "RELEASE-BODY");
    _ = try runTurn(h.turn(), "three");
    try std.testing.expectEqual(try number(two, "system_len"), try number(try requestLine(h, 2), "system_len"));
    var second = try skills.find(std.testing.allocator, std.testing.io, home, h.root);
    defer second.deinit();
    h.skills = &second;
    _ = try runTurn(h.turn(), "four");
    try std.testing.expect(try number(try requestLine(h, 3), "system_len") > try number(two, "system_len"));
}

const touch = "{\"tool_calls\":[{\"name\":\"shell\",\"args\":{\"command\":\"touch a\"}}]}\n{\"text\":\"ok\"}\n";
const hook_asks = "cat > /dev/null; printf '{\"hookSpecificOutput\":{\"hookEventName\":\"PreToolUse\",\"permissionDecision\":\"ask\",\"permissionDecisionReason\":\"check first\"}}'\n";
const hook_allows = "cat > /dev/null; printf '{\"hookSpecificOutput\":{\"hookEventName\":\"PreToolUse\",\"permissionDecision\":\"allow\"}}'\n";

fn lastResult(h: *LoopHarness) chat.ToolResult {
    var i = h.history.items.len;
    while (i > 0) : (i -= 1) if (h.history.items[i - 1].tool_result) |r| return r;
    unreachable;
}

test "M2c R18: a Claude Code-style PreToolUse deny keeps Bash from running, and its reason reaches the model" {
    const h = try LoopHarness.init(touch, 10, &.{tools.shell_tool.tool});
    defer h.deinit();
    h.permissions.setMode(.full_access);
    try h.addHook(.PreToolUse, "Bash", "cat > pre.json; printf '{\"hookSpecificOutput\":{\"hookEventName\":\"PreToolUse\",\"permissionDecision\":\"deny\",\"permissionDecisionReason\":\"no shell here\"}}'\n", false);
    try h.addHook(.PreToolUse, "Edit|Write", "touch wrong-matcher\n", false);
    const r = try runTurn(h.turn(), "go");
    try std.testing.expectEqual(loop.TurnResult.Status.done, r.status);
    try std.testing.expectError(error.FileNotFound, h.repoFile("a"));
    try std.testing.expectError(error.FileNotFound, h.repoFile("wrong-matcher"));
    const res = lastResult(h);
    try std.testing.expectEqual(chat.ToolStatus.denied, res.status);
    try std.testing.expectEqualStrings("denied by hook: no shell here", res.content);
    try expectHas(try h.readFakeLog(), "denied by hook: no shell here");
    const pre = try h.repoFile("pre.json");
    try expectHas(pre, "\"tool_name\":\"Bash\"");
    try expectHas(pre, "\"cx_tool_name\":\"shell\"");
    try expectHas(pre, "\"tool_input\":{\"command\":\"touch a\"}");
    try expectHas(pre, "\"tool_use_id\":");
}

test "M2c R14, R18: exit 2 denies with stderr as the reason" {
    const h = try LoopHarness.init(touch, 10, &.{tools.shell_tool.tool});
    defer h.deinit();
    h.permissions.setMode(.full_access);
    try h.addHook(.PreToolUse, "", "echo 'blocked by policy' >&2; exit 2\n", false);
    _ = try runTurn(h.turn(), "go");
    try std.testing.expectError(error.FileNotFound, h.repoFile("a"));
    try std.testing.expect(std.mem.startsWith(u8, lastResult(h).content, "denied by hook: blocked by policy"));
}

test "M2c R18: a hook's ask asks in auto, also over a session approval, and offers nothing to remember" {
    const h = try LoopHarness.init(touch, 10, &.{tools.shell_tool.tool});
    defer h.deinit();
    h.permissions.setMode(.auto);
    try h.permissions.rememberUnless(.session, .{ .command = .{ .words = &.{ "touch", "a" }, .start = false } }, null);
    try h.addHook(.PreToolUse, "Bash", hook_asks, false);
    h.surface_state.decision = .allow;
    _ = try runTurn(h.turn(), "go");
    try std.testing.expectEqual(@as(u32, 1), h.surface_state.asks);
    try std.testing.expectEqualStrings("a hook asks (test-user)", h.surface_state.reason());
    try std.testing.expect(!h.surface_state.offered);
    _ = try h.repoFile("a");
}

test "M2c R18: a user hook's allow lets a call run that would ask; a project hook's does not" {
    {
        const h = try LoopHarness.init(touch, 10, &.{tools.shell_tool.tool});
        defer h.deinit();
        try h.addHook(.PreToolUse, "", hook_allows, false);
        h.surface_state.decision = .deny;
        _ = try runTurn(h.turn(), "go");
        try std.testing.expectEqual(@as(u32, 0), h.surface_state.asks);
        _ = try h.repoFile("a");
    }
    {
        const h = try LoopHarness.init(touch, 10, &.{tools.shell_tool.tool});
        defer h.deinit();
        try h.addHook(.PreToolUse, "", hook_allows, true);
        h.surface_state.decision = .deny;
        _ = try runTurn(h.turn(), "go");
        try std.testing.expectEqual(@as(u32, 1), h.surface_state.asks);
        try std.testing.expectError(error.FileNotFound, h.repoFile("a"));
    }
}

test "M2c R18: headless, a hook's ask runs with --yes and is denied without it" {
    {
        const h = try LoopHarness.init(touch, 10, &.{tools.shell_tool.tool});
        defer h.deinit();
        h.permissions.setMode(.full_access);
        h.yes = true;
        try h.addHook(.PreToolUse, "", hook_asks, false);
        const r = try runTurn(h.turn(), "go");
        try std.testing.expectEqual(loop.TurnResult.Status.done, r.status);
        _ = try h.repoFile("a");
    }
    {
        const h = try LoopHarness.init(touch, 10, &.{tools.shell_tool.tool});
        defer h.deinit();
        h.permissions.setMode(.full_access);
        h.surface_state.decision = .deny_noninteractive;
        try h.addHook(.PreToolUse, "", hook_asks, false);
        const r = try runTurn(h.turn(), "go");
        try std.testing.expectEqual(loop.TurnResult.Status.denied_noninteractive, r.status);
        try std.testing.expectError(error.FileNotFound, h.repoFile("a"));
    }
}

const read_f = "{\"tool_calls\":[{\"name\":\"read\",\"args\":{\"path\":\"f.txt\"}}]}\n{\"text\":\"never\"}\n";

test "M2c R19: PostToolUse text is appended to the result the model sees, marked as hook text" {
    const h = try LoopHarness.init(read_f, 10, &tools.file_tools.list);
    defer h.deinit();
    try h.tmp.dir.writeFile(h.io, .{ .sub_path = "repo/f.txt", .data = "x\n" });
    try h.addHook(.PostToolUse, "Read", "cat > post.json; printf '{\"hookSpecificOutput\":{\"hookEventName\":\"PostToolUse\",\"additionalContext\":\"checked\"}}'\n", false);
    try h.addHook(.PostToolUse, "read", "echo 'lint failed' >&2; exit 2\n", false);
    _ = try runTurn(h.turn(), "go");
    const res = lastResult(h);
    try std.testing.expectEqual(chat.ToolStatus.ok, res.status);
    try expectHas(res.content, "\n\n<hook_output event=\"PostToolUse\">");
    try expectHas(res.content, "lint failed");
    try expectHas(res.content, "checked");
    try expectHas(try h.readFakeLog(), "<hook_output event=\\\"PostToolUse\\\">");
    const post = try h.repoFile("post.json");
    try expectHas(post, "\"tool_name\":\"Read\"");
    try expectHas(post, "\"tool_input\":{\"file_path\":\"f.txt\"}");
    try expectHas(post, "\"tool_response\":{");
    try expectHas(post, "\"status\":\"ok\"");
    try h.expectReplayable();
}

test "M2c R15: continue:false from PostToolUse ends the turn once the results are stored" {
    const h = try LoopHarness.init(read_f, 10, &tools.file_tools.list);
    defer h.deinit();
    try h.tmp.dir.writeFile(h.io, .{ .sub_path = "repo/f.txt", .data = "x\n" });
    try h.addHook(.PostToolUse, "", "printf '{\"continue\":false,\"stopReason\":\"enough\"}'\n", false);
    const r = try runTurn(h.turn(), "go");
    try std.testing.expectEqual(loop.TurnResult.Status.done, r.status);
    try std.testing.expectEqual(@as(u32, 1), r.steps);
    try std.testing.expect(h.history.items[h.history.items.len - 1].tool_result != null);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, try h.readFakeLog(), "\n"));
    try expectHas(h.surface_state.hookLines(), "stopped by hook: enough");
    try h.expectReplayable();
}

test "M2c R18: updatedInput is ignored, and said once a session" {
    const h = try LoopHarness.init(
        "{\"tool_calls\":[{\"name\":\"read\",\"args\":{\"path\":\"f.txt\"}},{\"name\":\"read\",\"args\":{\"path\":\"f.txt\"}}]}\n{\"text\":\"ok\"}\n",
        10,
        &tools.file_tools.list,
    );
    defer h.deinit();
    try h.tmp.dir.writeFile(h.io, .{ .sub_path = "repo/f.txt", .data = "x\n" });
    try h.addHook(.PreToolUse, "", "printf '{\"hookSpecificOutput\":{\"hookEventName\":\"PreToolUse\",\"updatedInput\":{\"file_path\":\"other\"}}}'\n", false);
    _ = try runTurn(h.turn(), "go");
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, h.surface_state.hookLines(), "hook PreToolUse: updatedInput is ignored"));
    try std.testing.expectEqual(chat.ToolStatus.ok, lastResult(h).status);
}

test "M2c: without memory for PreToolUse the call is denied with the gate's text" {
    const h = try LoopHarness.init("", 10, &.{tools.shell_tool.tool});
    defer h.deinit();
    try h.addHook(.PreToolUse, "", "exit 0\n", false);
    const pre = hooks_glue.preToolUse(h.turn(), std.testing.failing_allocator, .{ .id = "c1", .name = "shell", .args_json = "{\"command\":\"ls\"}" });
    try std.testing.expectEqualStrings(@import("gate.zig").out_of_memory_text, pre.deny.?);
}

test "M2c R14: without memory for PostToolUse the hook counts as failed and the result stays" {
    const h = try LoopHarness.init("", 10, &.{tools.shell_tool.tool});
    defer h.deinit();
    try h.addHook(.PostToolUse, "", "echo 'more'\n", false);
    var result: chat.ToolResult = .{ .call_id = "c1", .name = "shell", .content = "done" };
    try hooks_glue.postToolUse(h.turn(), std.testing.failing_allocator, .{ .id = "c1", .name = "shell", .args_json = "{\"command\":\"ls\"}" }, &result);
    try std.testing.expectEqualStrings("done", result.content);
    try expectHas(h.surface_state.hookLines(), "hook PostToolUse: out of memory");
}

test "M3b R26: a child fires SubagentStop with its fields, and no SessionStart, UserPromptSubmit or Stop" {
    const h = try LoopHarness.init("{\"tool_calls\":[{\"name\":\"todo\",\"args\":{\"todos\":[]}}]}\n{\"text\":\"found\"}\n", 10, tools.builtin(&.{}));
    defer h.deinit();
    try h.addHook(.SubagentStop, "", "cat > sub.json\n", false);
    try h.addHook(.PreToolUse, "", "cat > pre.json\n", false);
    try h.addHook(.Stop, "", "touch stop\n", false);
    try h.addHook(.UserPromptSubmit, "", "touch prompt\n", false);
    try h.addHook(.SessionStart, "", "touch start\n", false);
    const t = h.turn();
    t.hook_session = null;
    t.child = .{ .parent_session_id = "0123456789abcdef0123", .agent = "explore" };
    const r = try runTurn(t, "find it");
    try std.testing.expectEqual(loop.TurnResult.Status.done, r.status);
    const sub = try h.repoFile("sub.json");
    try expectHas(sub, "\"hook_event_name\":\"SubagentStop\"");
    try expectHas(sub, "\"stop_hook_active\":false,\"parent_session_id\":\"0123456789abcdef0123\",\"agent\":\"explore\"");
    const own = try std.fmt.allocPrint(h.history_arena.allocator(), "\"session_id\":\"{s}\"", .{h.sess.id});
    try expectHas(sub, own);
    try expectHas(try h.repoFile("pre.json"), own);
    for ([_][]const u8{ "stop", "prompt", "start" }) |name| try std.testing.expectError(error.FileNotFound, h.repoFile(name));
}

test "M3b R26: a SubagentStop block sends the child back, at most 3 times" {
    const h = try LoopHarness.init("{\"text\":\"a\"}\n{\"text\":\"b\"}\n{\"text\":\"c\"}\n{\"text\":\"d\"}\n", 10, &.{});
    defer h.deinit();
    try h.addHook(.SubagentStop, "", "cat >> subs.jsonl; echo >> subs.jsonl; echo 'look again' >&2; exit 2\n", false);
    const t = h.turn();
    t.hook_session = null;
    t.child = .{ .parent_session_id = "0123456789abcdef0123", .agent = "general" };
    const r = try runTurn(t, "go");
    try std.testing.expectEqual(@as(u32, 4), r.steps);
    const subs = try h.repoFile("subs.jsonl");
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, subs, "\"stop_hook_active\":false"));
    try std.testing.expectEqual(@as(usize, 3), std.mem.count(u8, subs, "\"stop_hook_active\":true"));
    var feedback: usize = 0;
    for (h.history.items) |m| if (m.role == .user and m.shown != null and m.shown.?.len == 0) {
        feedback += 1;
        try std.testing.expect(std.mem.startsWith(u8, m.text, "<hook_output event=\"SubagentStop\">"));
        try expectHas(m.text, "look again");
    };
    try std.testing.expectEqual(@as(usize, 3), feedback);
    try expectHas(h.surface_state.hookLines(), "hook SubagentStop: the task continued 3 times after SubagentStop; this block is ignored");
}

test "M3b R26: continue false from SubagentStop ends the child" {
    const h = try LoopHarness.init("{\"text\":\"a\"}\n{\"text\":\"b\"}\n", 10, &.{});
    defer h.deinit();
    try h.addHook(.SubagentStop, "", "printf '{\"continue\":false,\"stopReason\":\"enough\"}'\n", false);
    const t = h.turn();
    t.hook_session = null;
    t.child = .{ .parent_session_id = "0123456789abcdef0123", .agent = "general" };
    const r = try runTurn(t, "go");
    try std.testing.expectEqual(@as(u32, 1), r.steps);
    try expectHas(h.surface_state.hookLines(), "stopped by hook: enough");
}

const block_with_message = "printf '%s\\n' '{\"decision\":\"block\",\"reason\":\"keep going\",\"systemMessage\":\"stopping now\"}'\n";

test "C1 R20: a Stop block that comes after a cancel stores no feedback and does not continue the turn" {
    // Without a cancel, the same hook continues the turn: the check below is not vacuous.
    {
        const h = try LoopHarness.init("", 10, &.{});
        defer h.deinit();
        try h.addHook(.Stop, "", block_with_message, false);
        var arena = std.heap.ArenaAllocator.init(h.gpa);
        defer arena.deinit();
        try std.testing.expect(try hooks_glue.stopContinues(h.turn(), arena.allocator(), false));
        try std.testing.expectEqual(@as(usize, 1), h.history.items.len);
    }
    const h = try LoopHarness.init("", 10, &.{});
    defer h.deinit();
    try h.addHook(.Stop, "", block_with_message, false);
    // The cancel lands once the hook has run and blocked, while its system message is shown.
    h.surface_state.cancel_on_hook_notice = &h.cancel;
    const log_before = try h.sessionLog();
    var arena = std.heap.ArenaAllocator.init(h.gpa);
    defer arena.deinit();
    const t = h.turn();
    try std.testing.expect(!try hooks_glue.stopContinues(t, arena.allocator(), false));
    try std.testing.expect(h.cancel.load(.acquire));
    try expectHas(h.surface_state.hookLines(), "hook: stopping now");
    try std.testing.expectEqual(@as(u32, 0), t.hook_turn.stop_continues);
    try std.testing.expectEqual(@as(usize, 0), h.history.items.len);
    try std.testing.expectEqualStrings(log_before, try h.sessionLog());
    try expectLacks(try h.sessionLog(), "hook_output");
}
