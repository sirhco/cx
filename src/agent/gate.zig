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

/// Why approvals could not be read or stored.
pub const storeErrorText = permissions.storeErrorText;

pub const denied_by_user_text = "permission denied by user: this call did not run";
pub const denied_noninteractive_text = "permission required: rerun with --yes to approve tools in headless mode, or with another --mode (denied by policy: no one could approve this call, so it did not run)";
pub const denied_rule_asks_text = "permission required: a rule in the config asks before this call; rerun with --yes to approve it (denied by policy: no one could approve this call, so it did not run)";
pub const denied_danger_text = "permission required: this call is dangerous or touches secret files, which --yes does not approve, and no one could be asked, so it did not run";
pub const denied_unverified_text = "permission required: a \"deny\" rule may cover this call and cx cannot tell; only the user can allow it, so it did not run";
pub const denied_hook_asks_text = "permission required: a hook asks before this call; rerun with --yes to approve it (denied by policy: no one could approve this call, so it did not run)";
pub const denied_by_user_rule_text = "permission denied by a rule in the user's config: this call did not run";
pub const out_of_memory_text = "not run: out of memory or file handles while checking the permission";
/// Most bytes of a project's pattern shown to the model.
const max_shown_pattern = 200;

/// A call with everything found out about it. All of it lives in the arena given to `judge`,
/// which must live as long as the call runs, and needs to no longer: no result points into it.
pub const Judged = struct {
    facts: tools.targets.Facts,
    policy: *permissions.decide.Policy,
    verdict: Verdict,

    /// What the tool has to keep to.
    pub fn apply(j: *const Judged, ctx: *tools.Context) void {
        ctx.refused = j.facts.without == .refused;
        // One that no path is: `decided` without any would let every one pass.
        ctx.decided = if (ctx.refused) &.{.{ .abs = "", .real = null, .place = null }} else j.facts.paths;
        ctx.policy = j.policy;
        const unasked = j.verdict.decision == .allow and j.verdict.why == .mode and j.policy.mode == .auto;
        ctx.git_dir = if (unasked) j.facts.git_dir else null;
    }
};

/// What a decision takes besides the state: the conversation's skills and what PreToolUse hooks
/// said (M2c R18, R32).
pub const Extra = struct {
    /// Real paths of the found skills' folders.
    skill_roots: []const []const u8 = &.{},
    /// A user's hook allowed the call.
    hook_allows: bool = false,
    /// A hook asks; its config file.
    hook_asks: ?[]const u8 = null,
    /// The turn's agent's rules (M3b R7).
    agent_rules: []const permissions.decide.AgentRules = &.{},
    /// A worktree child's project (M3b R32), in place of `state.places`.
    places: ?permissions.patterns.Places = null,
};

/// `ctx.arena` holds the result. Notices a cancel of the task, so call it with that unblocked.
pub fn judge(state: *permissions.State, ctx: *tools.Context, tool: tools.Tool, call: chat.ToolCall, extra: Extra) error{ OutOfMemory, Canceled }!Judged {
    const policy = try ctx.arena.create(permissions.decide.Policy);
    // `collect` looks up what a command reads only when a rule is about that.
    policy.* = try policyWith(state, ctx.arena, extra);
    ctx.policy = policy;
    const facts = try tools.targets.collect(ctx, extra.places orelse state.places, tool, call);
    // Once more, as the facts can take a while: the mode may have changed.
    policy.* = try policyWith(state, ctx.arena, extra);
    var verdict = permissions.decide.decide(policy.*, facts.targets);
    if (extra.hook_asks) |source| verdict = hookAsks(verdict, source);
    return .{ .facts = facts, .policy = policy, .verdict = verdict };
}

fn policyWith(state: *permissions.State, arena: std.mem.Allocator, extra: Extra) error{OutOfMemory}!permissions.decide.Policy {
    var p = try state.policy(arena);
    if (extra.places) |at| p.places = at;
    p.places.skill_roots = extra.skill_roots;
    p.hook_allows = extra.hook_allows;
    p.agent_rules = extra.agent_rules;
    return p;
}

/// A hook that asks makes the call ask, whatever rules, approvals and the mode allow (R18). A
/// "deny" still denies, and danger or a rule that may deny stay the reason: `--yes` must not run
/// those.
fn hookAsks(v: Verdict, source: []const u8) Verdict {
    if (v.decision == .deny) return v;
    if (v.decision == .ask and (v.why == .danger or v.why == .unverified)) return v;
    return .{ .decision = .ask, .why = .{ .hook = source }, .target = v.target };
}

pub const Answer = union(enum) {
    run,
    /// The text of the denied result.
    denied: []const u8,
    /// The same, and nobody could be asked.
    nobody: []const u8,
};

/// Asks the user where the verdict says so. `preview`: only for `ask`. Nothing is
/// remembered once `cancel` is set, and after `error.Canceled` nothing was.
pub fn settle(arena: std.mem.Allocator, state: *permissions.State, s: surface.Surface, yes: bool, j: *const Judged, call: chat.ToolCall, preview: ?tools.Preview, cancel: *const std.atomic.Value(bool)) error{ OutOfMemory, Canceled }!Answer {
    const v = j.verdict;
    switch (v.decision) {
        .allow => return .run,
        .deny => return .{ .denied = switch (v.why) {
            .project_rule => |r| try projectRuleText(arena, r),
            .agent_rule => |x| try agentRuleText(arena, x),
            else => denied_by_user_rule_text,
        } },
        .ask => {},
    }
    if (yes) return switch (v.why) {
        .danger => .{ .nobody = denied_danger_text },
        .unverified => .{ .nobody = denied_unverified_text },
        else => .run,
    };
    // The tool refuses it, whatever the user would say. A headless turn ends as with any question.
    if (j.facts.without == .refused and s.asker != null) return .run;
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
            .user_rule, .project_rule => denied_rule_asks_text,
            .hook => denied_hook_asks_text,
            .agent_rule => |x| try agentAsksText(arena, x.agent),
            else => denied_noninteractive_text,
        } },
        .allow_session => .session,
        .allow_project => .project,
    };
    const approval = (if (scope == .session) offers.session else offers.project) orelse return .{ .denied = denied_by_user_text };
    state.rememberUnless(scope, approval, cancel) catch |e| {
        if (e == error.Canceled) return error.Canceled;
        // The user allowed the call, whatever became of the rest.
        const instead = if (e == error.UnusableRoot or e == error.UnusableApproval) "; allow it for the session instead" else "";
        s.onNotice(std.fmt.allocPrint(arena, "not remembered: {s}{s}", .{ storeErrorText(e), instead }) catch "not remembered: out of memory");
    };
    return .run;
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
        .hook => |source| try std.fmt.allocPrint(arena, "a hook asks ({s})", .{try shared.sanitize.line(arena, source)}),
        .agent_rule => |x| try std.fmt.allocPrint(arena, "agent {s} asks", .{x.agent}),
        .approval, .mode, .skill => "",
    };
}

/// M3b R7: a call an agent's rule denies.
fn agentRuleText(arena: std.mem.Allocator, x: permissions.decide.AgentRule) std.mem.Allocator.Error![]const u8 {
    const shown = try shared.sanitize.visible(arena, x.rule.pattern orelse "everything");
    const tool = if (x.rule.tool == .any) "*" else @tagName(x.rule.tool);
    return std.fmt.allocPrint(arena, "permission denied by the rules of agent {s} (deny {s}: {s}): this call did not run", .{ x.agent, tool, tools.sanitized(arena, shown, max_shown_pattern) });
}

/// M3b R7: an agent's ask, and nobody could be asked.
fn agentAsksText(arena: std.mem.Allocator, agent: []const u8) std.mem.Allocator.Error![]const u8 {
    return std.fmt.allocPrint(arena, "permission required: the rules of agent {s} ask before this call; rerun with --yes to approve it (denied by policy: no one could approve this call, so it did not run)", .{agent});
}

fn projectRuleText(arena: std.mem.Allocator, r: permissions.Rule) std.mem.Allocator.Error![]const u8 {
    const shown = try shared.sanitize.visible(arena, r.pattern orelse "everything");
    const tool = if (r.tool == .any) "*" else @tagName(r.tool);
    return std.fmt.allocPrint(arena, "permission denied by a rule in this project's config (deny {s}: {s}): this call did not run", .{ tool, tools.sanitized(arena, shown, max_shown_pattern) });
}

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
    notice_buf: [256]u8 = undefined,
    notice_len: usize = 0,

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
    fn notice(ctx: *anyopaque, text: []const u8) void {
        const q: *Asked = @ptrCast(@alignCast(ctx));
        q.notices += 1;
        q.notice_len = @min(text.len, q.notice_buf.len);
        @memcpy(q.notice_buf[0..q.notice_len], text[0..q.notice_len]);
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
    try std.testing.expectEqualStrings("not remembered: permissions.json cannot be read; correct or delete it", q.notice_buf[0..q.notice_len]);
    try std.testing.expectEqualStrings("broken", try h.tmp.dir.readFileAlloc(h.io, "home/permissions.json", h.history_arena.allocator(), .limited(100)));
    try h.tmp.dir.access(h.io, "repo/a", .{});
}

test "R18: what the file cannot hold can be allowed for the session, and the user is told" {
    const h = try LoopHarness.init(toolCall("shell", "{\"command\":\"touch a\"}") ++ done_line, 10, tools.builtin(&.{}));
    defer h.deinit();
    h.permissions.store.root = "/\xff";
    var q: Asked = .{ .answers = &.{.allow_project} };
    _ = try loop.runTurn(q.install(h.turn()), "go");
    try std.testing.expectEqualStrings("not remembered: the path of this project is not valid UTF-8, which permissions.json cannot hold; allow it for the session instead", q.notice_buf[0..q.notice_len]);
}

test "R6, R8, R23: what runs with --yes, and what is said when nobody can be asked" {
    const Case = struct { yes: bool = true, command: []const u8, rules: []const permissions.Rule = &.{}, user: []const permissions.Rule = &.{}, mode: permissions.Mode = .ask, status: loop.TurnResult.Status = .done, says: []const u8 };
    const deny_push = [_]permissions.Rule{.{ .tool = .shell, .pattern = "git push *", .action = .deny }};
    const ask_touch = [_]permissions.Rule{.{ .tool = .shell, .pattern = "touch *", .action = .ask }};
    const by_rule = "a rule in the config asks before this call; rerun with --yes";
    const by_danger = "--yes does not approve, and no one could be asked";
    for ([_]Case{
        .{ .command = "touch a", .says = "[exit code 0]" },
        .{ .command = "touch a", .rules = &ask_touch, .user = &ask_touch, .mode = .full_access, .says = "[exit code 0]" },
        .{ .yes = false, .command = "touch a", .status = .denied_noninteractive, .says = denied_noninteractive_text },
        .{ .yes = false, .command = "touch a", .rules = &ask_touch, .mode = .full_access, .status = .denied_noninteractive, .says = by_rule },
        .{ .yes = false, .command = "touch a", .user = &ask_touch, .mode = .full_access, .status = .denied_noninteractive, .says = by_rule },
        .{ .yes = false, .command = "rm -rf nothing", .status = .denied_noninteractive, .says = by_danger },
        .{ .yes = false, .command = "echo $(git push", .rules = &deny_push, .mode = .full_access, .status = .denied_noninteractive, .says = denied_unverified_text },
        .{ .command = "rm -rf $(git push", .rules = &deny_push, .status = .denied_noninteractive, .says = by_danger },
        .{ .command = "rm -rf nothing", .status = .denied_noninteractive, .says = by_danger },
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
        h.yes = c.yes;
        h.surface_state.decision = .deny_noninteractive;
        h.permissions.project_rules = c.rules;
        h.permissions.user_rules = c.user;
        h.permissions.setMode(c.mode);
        const r = try loop.runTurn(h.turn(), "go");
        try std.testing.expectEqual(c.status, r.status);
        if (c.yes) try std.testing.expectEqual(@as(u32, 0), h.surface_state.asks);
        const said = h.history.items[2].tool_result.?.content;
        errdefer std.debug.print("{s}\n", .{said});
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

fn resultAt(h: *const LoopHarness, i: usize) chat.ToolResult {
    return h.history.items[2 + i].tool_result.?;
}
fn has(r: chat.ToolResult, text: []const u8) bool {
    return std.mem.indexOf(u8, r.content, text) != null;
}

test "R13: only a call that runs because it is read-only in auto gets the checked repository" {
    const rule: permissions.Rule = .{ .tool = .shell, .action = .allow };
    for ([_]struct { permissions.Mode, Verdict, bool }{
        .{ .auto, .{ .decision = .allow, .why = .mode }, true },
        .{ .auto, .{ .decision = .allow, .why = .approval }, false },
        .{ .auto, .{ .decision = .allow, .why = .{ .user_rule = rule } }, false },
        .{ .auto, .{ .decision = .ask, .why = .mode }, false },
        .{ .auto, .{ .decision = .ask, .why = .{ .user_rule = rule } }, false },
        .{ .full_access, .{ .decision = .allow, .why = .mode }, false },
    }) |c| {
        errdefer std.debug.print("{t} {t} {t}\n", .{ c[0], c[1].decision, c[1].why });
        var policy: permissions.decide.Policy = .{ .mode = c[0], .places = .{ .root = "/p", .real_root = "/p", .home = null } };
        const j: Judged = .{ .policy = &policy, .verdict = c[1], .facts = .{ .git_dir = "/p/.git", .paths = &.{.{ .abs = "/p/a", .real = null, .place = null }} } };
        var ctx: tools.Context = undefined;
        ctx.git_dir = "/of/another/call";
        j.apply(&ctx);
        try std.testing.expectEqual(c[2], ctx.git_dir != null);
        if (ctx.git_dir) |d| try std.testing.expectEqualStrings("/p/.git", d);
        try std.testing.expectEqual(@as(?*const permissions.decide.Policy, &policy), ctx.policy);
        try std.testing.expectEqualStrings("/p/a", ctx.decided[0].abs);
    }
}

fn sh(h: *LoopHarness, line: []const u8) !void {
    const out = try shared.process.run(h.gpa, h.io, .{ .argv = &.{ "/bin/sh", "-c", line }, .cwd = h.root, .env = &h.env, .timeout_ms = 60_000, .cancel = &h.cancel, .max_output_bytes = 1 << 16 });
    defer h.gpa.free(out.output);
    if (out.exit_code == 0) return;
    std.debug.print("{s}\n{s}\n", .{ line, out.output });
    return error.CommandFailed;
}

test "R13: git gets the checked repository and a clean PATH only where nobody was asked" {
    // `helper` is found only in the PATH of the user, who has a folder of the project in it.
    const script = toolCall("shell", "{\"command\":\"git status && which helper\"}") ++ toolCall("shell", "{\"command\":\"touch x; which helper\"}") ++ done_line;
    const ask_git = [_]permissions.Rule{.{ .tool = .shell, .pattern = "git status", .action = .ask }};
    const C = struct {
        mode: permissions.Mode = .auto,
        rules: []const permissions.Rule = &.{},
        /// The settings of the repository start a program.
        starts: bool = false,
        yes: bool = false,
        answers: []const surface.Decision = &.{},
        /// The first command has the user's own environment. Null: it does not run.
        own: ?bool,
    };
    for ([_]C{
        .{ .answers = &.{.allow}, .own = false },
        .{ .yes = true, .own = false },
        .{ .rules = &ask_git, .answers = &.{ .allow, .allow }, .own = true },
        .{ .rules = &ask_git, .yes = true, .own = true },
        .{ .starts = true, .answers = &.{ .allow, .allow }, .own = true },
        .{ .starts = true, .answers = &.{ .deny, .allow }, .own = null },
        .{ .mode = .full_access, .own = true },
        .{ .mode = .ask, .answers = &.{ .allow, .allow }, .own = true },
    }, 0..) |c, i| {
        errdefer std.debug.print("case {d}\n", .{i});
        const h = try LoopHarness.init(script, 10, tools.builtin(&.{}));
        defer h.deinit();
        const a = h.history_arena.allocator();
        for ([_][2][]const u8{ .{ "GIT_CONFIG_GLOBAL", "/dev/null" }, .{ "GIT_CONFIG_SYSTEM", "/dev/null" }, .{ "HOME", h.base }, .{ "SHELL", "/bin/sh" }, .{ "PATH", try std.fmt.allocPrint(a, "{s}/bin:/usr/bin:/bin", .{h.root}) }, .{ "GIT_AUTHOR_NAME", "a" }, .{ "GIT_AUTHOR_EMAIL", "a@example.invalid" }, .{ "GIT_COMMITTER_NAME", "a" }, .{ "GIT_COMMITTER_EMAIL", "a@example.invalid" } }) |v| try h.env.put(v[0], v[1]);
        try sh(h, "git init -q && echo one > a && git add a && git commit -qm one && mkdir bin && printf '#!/bin/sh\\n' > bin/helper && printf '#!/bin/sh\\n/usr/bin/touch \"%s/../ran\"\\n' \"$PWD\" > bin/fs && chmod +x bin/helper bin/fs");
        if (c.starts) try sh(h, "git config core.fsmonitor ./bin/fs");
        h.yes = c.yes;
        h.permissions.user_rules = c.rules;
        h.permissions.setMode(c.mode);
        var q: Asked = .{ .answers = c.answers };
        _ = try loop.runTurn(q.install(h.turn()), "go");
        try std.testing.expectEqual(c.answers.len, q.n);
        const first = resultAt(h, 0);
        if (c.own) |own| {
            try std.testing.expect(has(first, "On branch"));
            try std.testing.expectEqual(own, has(first, "/bin/helper"));
        } else try std.testing.expectEqualStrings(denied_by_user_text, first.content);
        // What the first call got is gone.
        try std.testing.expect(has(h.history.items[4].tool_result.?, "/bin/helper"));
        const ran = if (h.tmp.dir.access(h.io, "ran", .{})) |_| true else |_| false;
        try std.testing.expectEqual(c.starts and c.own != null, ran);
    }
}

test "R21: rules about reading hold for commands and for searches, in every mode" {
    const rules = [_]permissions.Rule{.{ .tool = .read, .pattern = "gen/", .action = .deny }};
    const h = try LoopHarness.init("{\"tool_calls\":[{\"name\":\"shell\",\"args\":{\"command\":\"cat gen/b\"}},{\"name\":\"read\",\"args\":{\"path\":\"gen/b\"}},{\"name\":\"grep\",\"args\":{\"pattern\":\"word\"}},{\"name\":\"shell\",\"args\":{\"command\":\"cat a\"}}]}\n" ++ done_line, 10, tools.builtin(&.{}));
    defer h.deinit();
    try h.tmp.dir.createDirPath(h.io, "repo/gen");
    try h.tmp.dir.writeFile(h.io, .{ .sub_path = "repo/gen/b", .data = "word of gen\n" });
    try h.tmp.dir.writeFile(h.io, .{ .sub_path = "repo/a", .data = "word of a\n" });
    h.permissions.user_rules = &rules;
    h.permissions.setMode(.full_access);
    _ = try loop.runTurn(h.turn(), "go");
    for (0..2) |i| {
        try std.testing.expectEqual(chat.ToolStatus.denied, resultAt(h, i).status);
        try std.testing.expectEqualStrings(denied_by_user_rule_text, resultAt(h, i).content);
    }
    for (2..4) |i| try std.testing.expect(has(resultAt(h, i), "word of a"));
    try std.testing.expect(std.mem.indexOf(u8, try h.sessionLog(), "word of gen") == null);
}

test "a file that changes into a link to outside after the decision is not touched" {
    const S = struct {
        var h: *LoopHarness = undefined;
        fn swap() void {
            h.tmp.dir.deleteFile(h.io, "repo/f") catch return;
            h.tmp.dir.symLink(h.io, "../outside", "repo/f", .{}) catch {};
        }
        fn ask(ctx: *anyopaque, a: surface.Ask) surface.Decision {
            swap();
            return Asked.ask(ctx, a);
        }
        fn start(_: *anyopaque, _: chat.ToolCall) anyerror!void {
            swap();
        }
    };
    const patch = "{\"patch\":\"*** Begin Patch\\n*** Update File: f\\n@@\\n-same\\n+new\\n*** End Patch\"}";
    for ([_][]const u8{
        toolCall("write", "{\"path\":\"f\",\"content\":\"new\"}"),
        toolCall("edit", "{\"path\":\"f\",\"old_string\":\"same\",\"new_string\":\"new\"}"),
        toolCall("apply_patch", patch),
        toolCall("read", "{\"path\":\"f\"}"),
    }) |call| for ([_]bool{ true, false }) |asks| {
        const reads = std.mem.indexOf(u8, call, "\"read\"") != null;
        if (reads and asks) continue;
        errdefer std.debug.print("{s} {}\n", .{ call, asks });
        const script = try std.mem.concat(std.testing.allocator, u8, &.{ call, done_line });
        defer std.testing.allocator.free(script);
        const h = try LoopHarness.init(script, 10, tools.builtin(&.{}));
        defer h.deinit();
        S.h = h;
        // The same text, so that the check for changes since it was read does not see it.
        for ([_][]const u8{ "repo/f", "outside" }) |p| try h.tmp.dir.writeFile(h.io, .{ .sub_path = p, .data = "same\n" });
        try h.tool_state.reads.record(h.io, try std.fs.path.join(h.history_arena.allocator(), &.{ h.root, "f" }), "same\n");
        var q: Asked = .{ .answers = &.{.allow} };
        const t = q.install(h.turn());
        if (asks) t.surface.askPermissionFn = S.ask else {
            h.permissions.setMode(.accept_edits);
            t.surface.onToolStartFn = S.start;
        }
        _ = try loop.runTurn(t, "go");
        try std.testing.expectEqual(@intFromBool(asks), q.n);
        try std.testing.expectEqual(chat.ToolStatus.denied, resultAt(h, 0).status);
        try std.testing.expect(has(resultAt(h, 0), "f leads to another file than when this call was allowed; try again"));
        try std.testing.expect(!has(resultAt(h, 0), "same"));
        try std.testing.expectEqualStrings("same\n", try h.tmp.dir.readFileAlloc(h.io, "outside", h.history_arena.allocator(), .limited(100)));
    };
}

test "R14: a preview shows nothing of a file that was swapped after the decision" {
    const h = try LoopHarness.init(toolCall("write", "{\"path\":\"f\",\"content\":\"new\"}") ++ done_line, 10, tools.builtin(&.{}));
    defer h.deinit();
    for ([_][]const u8{ "repo/f", "outside" }) |p| try h.tmp.dir.writeFile(h.io, .{ .sub_path = p, .data = "same\n" });
    const reads = &h.tool_state.reads;
    try reads.record(h.io, try std.fs.path.join(h.history_arena.allocator(), &.{ h.root, "f" }), "same\n");
    h.surface_state.decision = .deny;
    const S = struct {
        /// When the preview waits for the list of files read.
        fn swap(l: *LoopHarness) void {
            const mutex = &l.tool_state.reads.mutex;
            while (mutex.state.load(.acquire) != .contended) l.io.sleep(.fromMilliseconds(1), .awake) catch break;
            l.tmp.dir.deleteFile(l.io, "repo/f") catch {};
            l.tmp.dir.symLink(l.io, "../outside", "repo/f", .{}) catch {};
            mutex.unlock(l.io);
        }
    };
    reads.mutex.lockUncancelable(h.io);
    var swap = h.io.concurrent(S.swap, .{h}) catch |e| {
        reads.mutex.unlock(h.io);
        return e;
    };
    defer swap.cancel(h.io);
    _ = try loop.runTurn(h.turn(), "go");
    try std.testing.expectEqual(@as(u32, 1), h.surface_state.asks);
    try std.testing.expectEqual(@as(u32, 0), h.surface_state.previews);
}

test "what a tool refuses after the decision is denied, with the reason" {
    if (std.posix.system.geteuid() == 0) return error.SkipZigTest; // root lists every folder
    const h = try LoopHarness.init(toolCall("read", "{\"path\":\"../home/auth.json\"}") ++ toolCall("read", "{\"path\":\"a\"}") ++ done_line, 10, tools.builtin(&.{}));
    defer h.deinit();
    try h.tmp.dir.writeFile(h.io, .{ .sub_path = "home/auth.json", .data = "KEY" });
    try h.tmp.dir.writeFile(h.io, .{ .sub_path = "repo/a", .data = "x" });
    try h.tmp.dir.hardLink("home/auth.json", h.tmp.dir, "repo/hard", h.io, .{});
    h.permissions.setMode(.full_access);
    const S = struct {
        var l: *LoopHarness = undefined;
        // cx can no longer list its own folder when the second call runs.
        fn start(_: *anyopaque, call: chat.ToolCall) anyerror!void {
            if (std.mem.indexOf(u8, call.args_json, "auth") == null) try l.tmp.dir.setFilePermissions(l.io, "home", .fromMode(0o300), .{});
        }
    };
    S.l = h;
    defer h.tmp.dir.setFilePermissions(h.io, "home", .fromMode(0o700), .{}) catch {};
    const t = h.turn();
    t.surface.onToolStartFn = S.start;
    _ = try loop.runTurn(t, "go");
    const second = h.history.items[4].tool_result.?;
    for ([_]chat.ToolResult{ resultAt(h, 0), second }) |r| try std.testing.expectEqual(chat.ToolStatus.denied, r.status);
    try std.testing.expect(has(resultAt(h, 0), "tools cannot read or change it"));
    try std.testing.expect(has(second, "cx cannot check its own folder (AccessDenied)"));
}

/// The calls that every file tool refuses, each for a file that it could use otherwise.
const private_calls = [_][]const u8{
    toolCall("read", "{\"path\":\"../home/permissions.json\"}"),
    toolCall("read", "{\"path\":\"../home/config.jsonc\"}"),
    toolCall("read", "{\"path\":\"../home/config.json.new\"}"),
    toolCall("read", "{\"path\":\"link\"}"),
    toolCall("read", "{\"path\":\"hard\"}"),
    toolCall("glob", "{\"pattern\":\"*\",\"path\":\"../home/sessions\"}"),
    toolCall("grep", "{\"pattern\":\"KEY\",\"path\":\"../home/config.jsonc\"}"),
    toolCall("write", "{\"path\":\"../home/permissions.json\",\"content\":\"x\"}"),
    toolCall("edit", "{\"path\":\"../home/config.jsonc\",\"old_string\":\"KEY\",\"new_string\":\"x\"}"),
    toolCall("apply_patch", "{\"patch\":\"*** Begin Patch\\n*** Add File: made\\n+x\\n*** Delete File: ../home/config.jsonc\\n*** End Patch\"}"),
    toolCall("apply_patch", "{\"patch\":\"*** Begin Patch\\n*** Update File: a\\n*** Move to: ../home/config.jsonc\\n*** End Patch\"}"),
    toolCall("apply_patch", "{\"patch\":\"*** Begin Patch\\n*** Delete File: ../home/config.jsonc\\n*** Add File: made\\n+x\\n*** End Patch\"}"),
};

fn privateFiles(h: *LoopHarness) !void {
    for ([_][2][]const u8{ .{ "home/permissions.json", "{}" }, .{ "home/config.jsonc", "KEY" }, .{ "home/notes", "x" }, .{ "repo/a", "x" } }) |f| try h.tmp.dir.writeFile(h.io, .{ .sub_path = f[0], .data = f[1] });
    try h.tmp.dir.symLink(h.io, "../home/config.jsonc", "repo/link", .{});
    try h.tmp.dir.hardLink("home/config.jsonc", h.tmp.dir, "repo/hard", h.io, .{});
}

/// None of `private_calls` did anything.
fn untouched(h: *LoopHarness) !void {
    const a = h.history_arena.allocator();
    for ([_][2][]const u8{ .{ "home/permissions.json", "{}" }, .{ "home/config.jsonc", "KEY" }, .{ "repo/a", "x" } }) |f| try std.testing.expectEqualStrings(f[1], try h.tmp.dir.readFileAlloc(h.io, f[0], a, .limited(100)));
    try std.testing.expectError(error.FileNotFound, h.tmp.dir.access(h.io, "repo/made", .{}));
}

const FakeUser = struct {
    fn question(_: *anyopaque, _: []const u8, _: []const []const u8) anyerror![]const u8 {
        return error.NotAsked;
    }
};

test "R14, R19: what the tools refuse because it is cx's own is refused without a question" {
    const read_other = toolCall("read", "{\"path\":\"../home/notes\"}");
    inline for (private_calls) |call| for (std.enums.values(permissions.Mode)) |mode| {
        errdefer std.debug.print("{t} {s}", .{ mode, call });
        const h = try LoopHarness.init(call ++ read_other ++ done_line, 10, tools.builtin(&.{}));
        defer h.deinit();
        try privateFiles(h);
        h.permissions.setMode(mode);
        var q: Asked = .{ .answers = &.{.deny} };
        const t = q.install(h.turn());
        t.surface.asker = .{ .ctx = h, .askFn = FakeUser.question };
        const r = try loop.runTurn(t, "go");
        try std.testing.expectEqual(loop.TurnResult.Status.done, r.status);
        try std.testing.expectEqual(chat.ToolStatus.denied, resultAt(h, 0).status);
        try std.testing.expect(has(resultAt(h, 0), tools.private_state) and has(resultAt(h, 0), "tools cannot read or change it"));
        try untouched(h);
        // The next one of another file there asks, and can be remembered.
        const second = h.history.items[4].tool_result.?;
        if (mode == .full_access) {
            try std.testing.expectEqual(@as(usize, 0), q.n);
            try std.testing.expectEqual(chat.ToolStatus.ok, second.status);
        } else {
            try std.testing.expectEqual(@as(usize, 1), q.n);
            try std.testing.expect(q.offered[0]);
            try std.testing.expectEqualStrings("outside the project", q.reason(0));
            try std.testing.expectEqualStrings(denied_by_user_text, second.content);
        }
        const p = try h.permissions.policy(h.history_arena.allocator());
        try std.testing.expect(p.session_approvals.len == 0 and p.project_approvals.len == 0);
    };
}

test "R14, R19: a deny rule and a headless turn say of cx's own files what they say of others" {
    const deny = [_]permissions.Rule{ .{ .tool = .read, .action = .deny }, .{ .tool = .edit, .action = .deny } };
    inline for (private_calls) |call| for ([_]struct { bool, bool, bool }{ .{ false, false, false }, .{ true, false, false }, .{ false, true, false }, .{ false, true, true } }) |c| {
        const yes, const rule, const user = c;
        errdefer std.debug.print("yes {}, rule {}, user {}: {s}", .{ yes, rule, user, call });
        const h = try LoopHarness.init(call ++ done_line, 10, tools.builtin(&.{}));
        defer h.deinit();
        try privateFiles(h);
        h.yes = yes;
        h.surface_state.decision = .deny_noninteractive;
        if (rule) h.permissions.user_rules = &deny;
        const t = h.turn();
        if (user) t.surface.asker = .{ .ctx = h, .askFn = FakeUser.question };
        const r = try loop.runTurn(t, "go");
        // A file in the project, for all that is known by its name.
        const asks = !yes and !rule and std.mem.indexOf(u8, call, "\"hard\"") == null;
        const out = resultAt(h, 0);
        errdefer std.debug.print("{t} {s}\n", .{ out.status, out.content });
        try std.testing.expectEqual(@as(loop.TurnResult.Status, if (asks) .denied_noninteractive else .done), r.status);
        try std.testing.expectEqual(chat.ToolStatus.denied, out.status);
        if (rule) try std.testing.expectEqualStrings(denied_by_user_rule_text, out.content);
        if (yes) try std.testing.expect(has(out, "tools cannot read or change it"));
        try untouched(h);
    };
}

test "R14, R19: a path that cx cannot judge asks as before, and the tool refuses it" {
    if (std.posix.system.geteuid() == 0) return error.SkipZigTest; // root lists every folder
    const h = try LoopHarness.init(toolCall("read", "{\"path\":\"../home/config.jsonc\"}") ++ done_line, 10, tools.builtin(&.{}));
    defer h.deinit();
    try privateFiles(h);
    try h.tmp.dir.setFilePermissions(h.io, "home", .fromMode(0o300), .{});
    defer h.tmp.dir.setFilePermissions(h.io, "home", .fromMode(0o700), .{}) catch {};
    var q: Asked = .{ .answers = &.{.allow} };
    const t = q.install(h.turn());
    t.surface.asker = .{ .ctx = h, .askFn = FakeUser.question };
    _ = try loop.runTurn(t, "go");
    try std.testing.expectEqual(@as(usize, 1), q.n);
    try std.testing.expectEqual(chat.ToolStatus.denied, resultAt(h, 0).status);
    try std.testing.expect(has(resultAt(h, 0), "cx cannot check its own folder"));
}

test "a cancel while a call is judged ends the turn, and nobody is asked" {
    const h = try LoopHarness.init(toolCall("shell", "{\"command\":\"touch a\"}") ++ done_line, 10, tools.builtin(&.{}));
    defer h.deinit();
    const S = struct {
        fn cancel(l: *LoopHarness) void {
            const mutex = &l.permissions.mutex;
            while (mutex.state.load(.acquire) != .contended) l.io.sleep(.fromMilliseconds(1), .awake) catch break;
            l.cancel.store(true, .release);
            mutex.unlock(l.io);
        }
    };
    h.permissions.mutex.lockUncancelable(h.io);
    var cancel = h.io.concurrent(S.cancel, .{h}) catch |e| {
        h.permissions.mutex.unlock(h.io);
        return e;
    };
    defer cancel.cancel(h.io);
    const r = try loop.runTurn(h.turn(), "go");
    try std.testing.expectEqual(loop.TurnResult.Status.cancelled, r.status);
    try std.testing.expectEqual(chat.ToolStatus.cancelled, resultAt(h, 0).status);
    try std.testing.expectEqual(@as(u32, 0), h.surface_state.asks);
    try std.testing.expectError(error.FileNotFound, h.tmp.dir.access(h.io, "repo/a", .{}));
}

test "R8: without memory for the decision the call does not run, and the model is told" {
    const S = struct {
        var failing: std.testing.FailingAllocator = undefined;
        /// From the end of the first call to that of the second one there is no memory.
        fn finish(_: *anyopaque, call: chat.ToolCall, _: chat.ToolResult, _: u64, _: tools.Shown) void {
            failing.fail_index = if (std.mem.eql(u8, call.name, "nope")) failing.alloc_index else std.math.maxInt(usize);
        }
    };
    const h = try LoopHarness.init("{\"tool_calls\":[{\"name\":\"nope\"},{\"name\":\"shell\",\"args\":{\"command\":\"touch a\"}}]}\n" ++ done_line, 10, tools.builtin(&.{}));
    defer h.deinit();
    S.failing = .init(h.gpa, .{});
    h.yes = true;
    const t = h.turn();
    t.gpa = S.failing.allocator();
    t.surface.onToolFinishFn = S.finish;
    _ = try loop.runTurn(t, "go");
    try std.testing.expectEqual(chat.ToolStatus.denied, resultAt(h, 1).status);
    try std.testing.expectEqualStrings(out_of_memory_text, resultAt(h, 1).content);
    try std.testing.expectError(error.FileNotFound, h.tmp.dir.access(h.io, "repo/a", .{}));
}

test "R14, R16: an answer that was not offered allows nothing, and one for the session counts for later edits" {
    const write = toolCall("write", "{\"path\":\"a\",\"content\":\"x\"}");
    for ([_]surface.Decision{ .allow_project, .allow_session }) |answer| {
        const h = try LoopHarness.init(write ++ toolCall("write", "{\"path\":\"b\",\"content\":\"x\"}") ++ done_line, 10, tools.builtin(&.{}));
        defer h.deinit();
        var q: Asked = .{ .answers = &.{ answer, .deny } };
        _ = try loop.runTurn(q.install(h.turn()), "go");
        try std.testing.expectEqual(@as(usize, 0), q.notices);
        const runs = answer == .allow_session;
        try std.testing.expectEqual(@as(usize, if (runs) 1 else 2), q.n);
        if (!runs) try std.testing.expectEqualStrings(denied_by_user_text, resultAt(h, 0).content);
        for ([_][]const u8{ "repo/a", "repo/b" }) |p| {
            if (runs) try h.tmp.dir.access(h.io, p, .{}) else try std.testing.expectError(error.FileNotFound, h.tmp.dir.access(h.io, p, .{}));
        }
    }
}

test "R10: nothing runs any more when a read is asked about" {
    const S = struct {
        var ended: std.atomic.Value(bool) = .init(false);
        var before_question = false;
        fn slow(ctx: *tools.Context, _: std.json.Value) anyerror!tools.Output {
            try ctx.io.sleep(.fromMilliseconds(200), .awake);
            ended.store(true, .release);
            return .{ .text = "r" };
        }
        fn ask(_: *anyopaque, _: surface.Ask) surface.Decision {
            before_question = ended.load(.acquire);
            return .deny;
        }
        const list = tools.file_tools.list ++ [_]tools.Tool{.{ .name = "slow", .description = "", .schema_json = "{}", .effect = .read, .run = slow }};
    };
    const h = try LoopHarness.init("{\"tool_calls\":[{\"name\":\"slow\"},{\"name\":\"read\",\"args\":{\"path\":\".env\"}}]}\n" ++ done_line, 10, &S.list);
    defer h.deinit();
    S.ended.store(false, .release);
    S.before_question = false;
    const t = h.turn();
    t.surface.askPermissionFn = S.ask;
    _ = try loop.runTurn(t, "go");
    try std.testing.expect(S.before_question);
}

test "a call that was let through for its refusal does nothing when its tool accepts it" {
    const h = try LoopHarness.init("", 10, &.{});
    defer h.deinit();
    for ([_][]const u8{ "repo/a", "repo/gone" }) |p| try h.tmp.dir.writeFile(h.io, .{ .sub_path = p, .data = "SECRET\n" });
    var arena = std.heap.ArenaAllocator.init(h.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var policy: permissions.decide.Policy = .{ .mode = .ask, .places = .{ .root = h.root, .real_root = h.root, .home = null } };
    const j: Judged = .{ .policy = &policy, .verdict = .{ .decision = .allow, .why = .mode }, .facts = .{ .without = .refused } };
    const t = h.turn();
    const r = tools.Registry.init(tools.builtin(&h.cfg));
    for ([_][2][]const u8{
        .{ "read", "{\"path\":\"a\"}" },
        .{ "glob", "{\"pattern\":\"*\"}" },
        .{ "grep", "{\"pattern\":\"SECRET\"}" },
        .{ "grep", "{\"pattern\":\"SECRET\",\"path\":\"a\"}" },
        .{ "write", "{\"path\":\"ran\",\"content\":\"x\"}" },
        .{ "apply_patch", "{\"patch\":\"*** Begin Patch\\n*** Add File: ran\\n+x\\n*** End Patch\"}" },
        .{ "apply_patch", "{\"patch\":\"*** Begin Patch\\n*** Delete File: gone\\n*** End Patch\"}" },
        .{ "shell", "{\"command\":\"touch ran\"}" },
        .{ "shell", "{\"command\":\"touch ran\",\"background\":true}" },
        .{ "web_fetch", "{\"url\":\"http://127.0.0.1:1/\"}" },
    }) |c| {
        errdefer std.debug.print("{s} {s}\n", .{ c[0], c[1] });
        var ctx: tools.Context = .{ .gpa = h.gpa, .io = h.io, .arena = a, .env = t.env, .root = t.root, .cfg = t.cfg, .session = t.session, .reads = &t.tool_state.reads, .todos = &t.tool_state.todos, .cancel = t.cancel, .net = t.net, .shells = &t.tool_state.shells, .fetches = &t.tool_state.fetches, .mounts = &t.tool_state.mounts, .asker = null };
        j.apply(&ctx);
        const out = r.execute(&ctx, .{ .id = "1", .name = c[0], .args_json = c[1] });
        errdefer std.debug.print("{t} {s}\n", .{ out.status, out.content });
        try std.testing.expectEqual(.denied, out.status);
        try std.testing.expect(!has(out, "SECRET"));
    }
    try std.testing.expectError(error.FileNotFound, h.tmp.dir.access(h.io, "repo/ran", .{}));
    try h.tmp.dir.access(h.io, "repo/gone", .{});
}

test "R6, R10: without file handles a call that asks or is denied does not run" {
    const h = try LoopHarness.init("", 10, &.{});
    defer h.deinit();
    const io = h.io;
    for ([_][]const u8{ "repo/.cx/sessions", "repo/gen" }) |p| try h.tmp.dir.createDirPath(io, p);
    for ([_][]const u8{ "repo/gen/b", "repo/gen/.env" }) |p| try h.tmp.dir.writeFile(io, .{ .sub_path = p, .data = "x" });
    for ([_][2][]const u8{ .{ "gen/b", "repo/lnk" }, .{ "gen", "repo/dir" }, .{ "gen/.env", "repo/notes" }, .{ "../a", "repo/gen/to_a" } }) |l| try h.tmp.dir.symLink(io, l[0], l[1], .{});
    try h.env.put("CX_HOME", try std.fs.path.join(h.history_arena.allocator(), &.{ h.root, ".cx" }));
    try h.env.put("PATH", "/usr/bin:/bin"); // or no command is read-only
    const deny = [_]permissions.Rule{ .{ .tool = .read, .pattern = "gen/", .action = .deny }, .{ .tool = .edit, .pattern = "gen/", .action = .deny } };
    const t = h.turn();
    var without: usize = 0;
    for ([_]struct { []const u8, []const u8, permissions.Mode, permissions.Decision }{
        .{ "shell", "{\"command\":\"ls .cx/sessions\"}", .auto, .ask },
        .{ "shell", "{\"command\":\"cat notes\"}", .auto, .ask },
        .{ "shell", "{\"command\":\"cat lnk\"}", .full_access, .deny },
        .{ "shell", "{\"command\":\"cd dir && cat b\"}", .full_access, .deny },
        .{ "shell", "{\"command\":\"cat dir/../lnk\"}", .full_access, .deny },
        .{ "read", "{\"path\":\"lnk\"}", .full_access, .deny },
        .{ "grep", "{\"path\":\"dir\",\"pattern\":\"x\"}", .full_access, .deny },
        .{ "write", "{\"path\":\"dir/new\",\"content\":\"x\"}", .full_access, .deny },
        .{ "apply_patch", "{\"patch\":\"*** Begin Patch\\n*** Delete File: dir/b\\n*** End Patch\"}", .full_access, .deny },
        .{ "apply_patch", "{\"patch\":\"*** Begin Patch\\n*** Delete File: dir/to_a\\n*** End Patch\"}", .full_access, .deny },
    }) |c| {
        h.permissions.user_rules = if (c[3] == .deny) &deny else &.{};
        h.permissions.setMode(c[2]);
        const tool = for (tools.builtin(&h.cfg)) |x| {
            if (std.mem.eql(u8, x.name, c[0])) break x;
        } else unreachable;
        // How many may be open at once; they are numbered from the lowest free one. Null: no limit.
        for ([_]?u32{ null, 0, 1, 2, 3 }) |handles| {
            errdefer std.debug.print("{s} {s}, {?d} handles\n", .{ c[0], c[1], handles });
            var arena = std.heap.ArenaAllocator.init(h.gpa);
            defer arena.deinit();
            var ctx: tools.Context = .{ .gpa = h.gpa, .io = io, .arena = arena.allocator(), .env = t.env, .root = t.root, .cfg = t.cfg, .session = t.session, .reads = &t.tool_state.reads, .todos = &t.tool_state.todos, .cancel = t.cancel, .net = t.net, .shells = &t.tool_state.shells, .fetches = &t.tool_state.fetches, .mounts = &t.tool_state.mounts, .asker = null };
            const was = try std.posix.getrlimit(.NOFILE);
            if (handles) |n| {
                const free = try std.posix.openat(std.posix.AT.FDCWD, "/", .{}, 0);
                (std.Io.File{ .handle = free, .flags = .{ .nonblocking = false } }).close(io);
                try std.posix.setrlimit(.NOFILE, .{ .cur = @intCast(@as(u32, @intCast(free)) + n), .max = was.max });
            }
            // Tests run one after the other, and nothing else is opened before the limit is back.
            const judged = judge(&h.permissions, &ctx, tool, .{ .id = "1", .name = c[0], .args_json = c[1] }, .{});
            std.posix.setrlimit(.NOFILE, was) catch @panic("the limit stays");
            const j = judged catch |e| {
                try std.testing.expect(e == error.OutOfMemory and handles != null);
                without += 1;
                continue;
            };
            try std.testing.expectEqual(c[3], j.verdict.decision);
        }
    }
    try std.testing.expect(without > 0);
}

test "M2c R18, R32: a hook that asks asks over approvals and the mode, offers no approval, and --yes runs it; skills' reads run" {
    const h = try LoopHarness.init("", 10, tools.builtin(&.{}));
    defer h.deinit();
    const io = h.io;
    h.permissions.setMode(.auto);
    var cancel = std.atomic.Value(bool).init(false);
    try h.permissions.rememberUnless(.session, .{ .command = .{ .words = &.{ "touch", "a" }, .start = false } }, &cancel);
    try h.tmp.dir.createDirPath(io, "home/skills/pdf");
    try h.tmp.dir.writeFile(io, .{ .sub_path = "home/skills/pdf/forms.md", .data = "x" });
    const skill_dir = try std.fs.path.join(h.history_arena.allocator(), &.{ h.base, "home/skills/pdf" });
    const C = struct { name: []const u8, args: []const u8, extra: Extra, decision: permissions.Decision, why: std.meta.Tag(permissions.decide.Why) };
    const hook: ?[]const u8 = "/p/cx.jsonc";
    const forms = try std.fmt.allocPrint(h.history_arena.allocator(), "{{\"path\":\"{s}/forms.md\"}}", .{skill_dir});
    for ([_]C{
        .{ .name = "read", .args = "{\"path\":\"a\"}", .extra = .{}, .decision = .allow, .why = .mode },
        .{ .name = "read", .args = "{\"path\":\"a\"}", .extra = .{ .hook_asks = hook }, .decision = .ask, .why = .hook },
        .{ .name = "shell", .args = "{\"command\":\"touch a\"}", .extra = .{}, .decision = .allow, .why = .approval },
        .{ .name = "shell", .args = "{\"command\":\"touch a\"}", .extra = .{ .hook_asks = hook }, .decision = .ask, .why = .hook },
        .{ .name = "shell", .args = "{\"command\":\"rm -rf b\"}", .extra = .{ .hook_asks = hook }, .decision = .ask, .why = .danger },
        .{ .name = "write", .args = "{\"path\":\"b\",\"content\":\"\"}", .extra = .{ .hook_allows = true }, .decision = .allow, .why = .approval },
        .{ .name = "read", .args = forms, .extra = .{}, .decision = .ask, .why = .outside },
        .{ .name = "read", .args = forms, .extra = .{ .skill_roots = &.{skill_dir} }, .decision = .allow, .why = .skill },
    }) |c| {
        errdefer std.debug.print("{s} {s}\n", .{ c.name, c.args });
        var arena = std.heap.ArenaAllocator.init(h.gpa);
        defer arena.deinit();
        const t = h.turn();
        var ctx = loop.context(t, arena.allocator());
        const tool = t.registry.find(c.name).?;
        const call: chat.ToolCall = .{ .id = "1", .name = c.name, .args_json = c.args };
        const j = try judge(&h.permissions, &ctx, tool, call, c.extra);
        try std.testing.expectEqual(c.decision, j.verdict.decision);
        try std.testing.expectEqual(c.why, std.meta.activeTag(j.verdict.why));
        if (c.why != .hook) continue;
        // Only one-time answers, and the hook is named.
        var q: Asked = .{ .answers = &.{ .allow, .deny_noninteractive } };
        const s = q.install(t).surface;
        try std.testing.expect(try settle(arena.allocator(), &h.permissions, s, false, &j, call, null, &cancel) == .run);
        try std.testing.expectEqualStrings("a hook asks (/p/cx.jsonc)", q.reason(0));
        try std.testing.expect(!q.offered[0]);
        try std.testing.expectEqualStrings(denied_hook_asks_text, (try settle(arena.allocator(), &h.permissions, s, false, &j, call, null, &cancel)).nobody);
        // --yes runs it without asking.
        try std.testing.expect(try settle(arena.allocator(), &h.permissions, s, true, &j, call, null, &cancel) == .run);
        try std.testing.expectEqual(@as(usize, 2), q.n);
    }
}

test "M3b R7: what an agent's rules say" {
    var s = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer s.deinit();
    const a = s.allocator();
    const deny_all: permissions.Rule = .{ .tool = .edit, .action = .deny };
    const deny_one: permissions.Rule = .{ .tool = .shell, .pattern = "git push *", .action = .deny };
    try std.testing.expectEqualStrings("permission denied by the rules of agent plan (deny edit: everything): this call did not run", try agentRuleText(a, .{ .agent = "plan", .rule = deny_all }));
    try std.testing.expectEqualStrings("permission denied by the rules of agent rev (deny shell: git push *): this call did not run", try agentRuleText(a, .{ .agent = "rev", .rule = deny_one }));
    const asked: Verdict = .{ .decision = .ask, .why = .{ .agent_rule = .{ .agent = "plan", .rule = deny_all } } };
    try std.testing.expectEqualStrings("agent plan asks", try reasonText(a, asked));
    try std.testing.expectEqualStrings("permission required: the rules of agent plan ask before this call; rerun with --yes to approve it (denied by policy: no one could approve this call, so it did not run)", try agentAsksText(a, "plan"));
}
