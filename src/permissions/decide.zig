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
    /// A user's hook allowed this call (M2c R18): a one-time approval of it.
    hook_allows: bool = false,
    /// The rules of the agents the call runs under (M3b R7). They only narrow.
    agent_rules: []const AgentRules = &.{},

    /// Whether a rule needs to know what a command reads.
    pub fn asksAboutReading(p: Policy) bool {
        for ([_][]const types.Rule{ p.user_rules, p.project_rules }) |rules| for (rules) |r| {
            if (patterns.aboutReading(r)) return true;
        };
        for (p.agent_rules) |ar| for (ar.rules) |r| {
            if (patterns.aboutReading(r)) return true;
        };
        return false;
    }
};

/// An agent's `permissions` (M3b R1): `ask` and `deny` only.
pub const AgentRules = struct { agent: []const u8, rules: []const types.Rule };

/// The agent rule that decided, and whose it is.
pub const AgentRule = struct { agent: []const u8, rule: types.Rule };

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
    /// A PreToolUse hook asks (M2c R18); its config file.
    hook: []const u8,
    /// A read in the folder of a skill (M2c R32).
    skill,
    /// An agent's rule denies or asks (M3b R7). Its ask takes no approval.
    agent_rule: AgentRule,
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
        var v = worse(one(p, t), byAgents(p, t));
        v.target = i;
        if (i == 0 or rank(v) > rank(out)) out = v;
    }
    return out;
}

/// M3b R7: the worse of the two. Between asks of the same rank the agent's is told (its
/// question offers no approval); a deny of the conversation's rules is told before an agent's.
fn worse(base: Verdict, agent: ?Verdict) Verdict {
    const x = agent orelse return base;
    if (rank(x) > rank(base)) return x;
    if (base.decision == .ask and x.decision == .ask and rank(x) == rank(base)) return x;
    return base;
}

/// The agents' verdict: a deny that matches denies; a deny that may match, or an ask that
/// matches or may, asks; else none. Approvals, allow rules and the mode play no part.
fn byAgents(p: Policy, t: Target) ?Verdict {
    var ask: ?Verdict = null;
    for (p.agent_rules) |ar| for (ar.rules) |r| {
        const m = patterns.rule(r, t, p.places);
        if (m == .no) continue;
        const v: Verdict = .{ .decision = if (m == .yes and r.action == .deny) .deny else .ask, .why = .{ .agent_rule = .{ .agent = ar.agent, .rule = r } } };
        if (v.decision == .deny) return v;
        ask = ask orelse v;
    };
    return ask;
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
    if (inSkill(p.places, t)) return .{ .decision = .allow, .why = .skill };
    if (last(p.project_rules, t, p.places)) |r| return .{ .decision = .ask, .why = .{ .project_rule = r } };
    for ([_][]const types.Approval{ p.session_approvals, p.project_approvals }) |list| for (list) |a| {
        if (patterns.approval(a, t)) return .{ .decision = .allow, .why = .approval };
    };
    if (p.hook_allows) return .{ .decision = .allow, .why = .approval };
    if (last(p.user_rules, t, p.places)) |r| return .{ .decision = r.action, .why = .{ .user_rule = r } };
    return byMode(p.mode, t);
}

/// R32: a read of what is in a found skill's folder, judged by the real path. A folder that is
/// the project's root or holds it counts for nothing: a project skill that links there would
/// otherwise let the whole project, or more, be read without asking.
fn inSkill(at: patterns.Places, t: Target) bool {
    const x = switch (t.subject) {
        .read => |x| x,
        else => return false,
    };
    for (at.skill_roots) |root| {
        if (patterns.below(at.real_root, root) != null or patterns.below(at.root, root) != null) continue;
        if (patterns.below(x.real, root) != null) return true;
    }
    return false;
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
    // M3b R7: an agent's deny leaves the file out; its ask, what is in it.
    for (p.agent_rules) |ar| for (ar.rules) |r| {
        if (r.action == .deny and patterns.rule(r, t, p.places) != .no) return true;
    };
    if (!contents) return false;
    for (p.agent_rules) |ar| for (ar.rules) |r| {
        if (r.action == .ask and patterns.rule(r, t, p.places) == .yes) return true;
    };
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
        .web, .other, .mcp => return ask,
    }
}

test "R6, R21: each rule may be about a call of which cx cannot tell what it touches" {
    const at: patterns.Places = .{ .root = "/p", .real_root = "/p", .home = null };
    const unknown: Target = .{ .subject = .other, .text = "shell", .danger = "cx cannot tell what it touches" };
    const plain: Target = .{ .subject = .other, .text = "mcp" };
    const C = struct { types.Rule, Verdict, Verdict };
    const run: Verdict = .{ .decision = .allow, .why = .mode };
    for ([_]types.Tool{ .read, .edit, .shell, .web, .any }) |tool| for ([_]types.Rule{
        .{ .tool = tool, .pattern = "a", .action = .deny },
        .{ .tool = tool, .pattern = "a", .action = .deny, .unclear = true },
    }) |r| for ([_]bool{ false, true }) |project| {
        errdefer std.debug.print("{t} {} {}\n", .{ tool, r.unclear, project });
        const p: Policy = .{ .mode = .full_access, .user_rules = if (project) &.{} else &.{r}, .project_rules = if (project) &.{r} else &.{}, .places = at };
        const v = decide(p, &.{unknown});
        try std.testing.expect(v.decision == .ask and v.why == .unverified);
        // The danger is told where it counts.
        var q = p;
        q.mode = .auto;
        try std.testing.expect(decide(q, &.{unknown}).why == .danger);
        if (!r.unclear) try std.testing.expectEqual(run, decide(p, &.{plain}));
    };
    const all: types.Rule = .{ .tool = .any, .action = .deny };
    const star: types.Rule = .{ .tool = .any, .pattern = "*", .action = .deny };
    const shell: types.Rule = .{ .tool = .shell, .action = .deny };
    const unclear: types.Rule = .{ .tool = .any, .action = .deny, .unclear = true };
    const ask: types.Rule = .{ .tool = .read, .pattern = "a", .action = .ask };
    const allow: types.Rule = .{ .tool = .any, .action = .allow };
    for ([_]C{
        .{ all, .{ .decision = .deny, .why = .{ .user_rule = all } }, .{ .decision = .deny, .why = .{ .user_rule = all } } },
        .{ star, .{ .decision = .deny, .why = .{ .user_rule = star } }, .{ .decision = .deny, .why = .{ .user_rule = star } } },
        .{ shell, .{ .decision = .ask, .why = .{ .unverified = shell } }, run },
        .{ unclear, .{ .decision = .ask, .why = .{ .unverified = unclear } }, .{ .decision = .ask, .why = .{ .unverified = unclear } } },
        .{ ask, .{ .decision = .ask, .why = .{ .user_rule = ask } }, run },
        .{ allow, run, .{ .decision = .allow, .why = .{ .user_rule = allow } } },
    }) |c| {
        errdefer std.debug.print("{t} {t} {?s}\n", .{ c[0].tool, c[0].action, c[0].pattern });
        const p: Policy = .{ .mode = .full_access, .user_rules = &.{c[0]}, .session_approvals = &.{ .edits, .{ .site = "" }, .{ .command = .{ .words = &.{}, .start = true } }, .{ .folder = .{ .path = "/", .edit = false } } }, .places = at };
        try std.testing.expectEqualDeep(c[1], decide(p, &.{unknown}));
        try std.testing.expectEqualDeep(c[2], decide(p, &.{plain}));
        const offers = try @import("suggest.zig").offers(std.testing.failing_allocator, p, &.{unknown}, c[1]);
        try std.testing.expect(offers.session == null and offers.project == null);
    }
    try std.testing.expectEqual(run, decide(.{ .mode = .full_access, .places = at }, &.{unknown}));
}

test "M2c R32: what is in a found skill's folder is read without asking, after deny rules, danger and unverified" {
    const at: patterns.Places = .{ .root = "/p", .real_root = "/p", .home = "/h", .skill_roots = &.{ "/h/.cx/skills/pdf", "/p/.cx/skills/lint" } };
    const C = struct { Target, []const types.Rule, []const types.Rule, Verdict };
    const in_user: Target = .{ .subject = .{ .read = .{ .given = "/h/.cx/skills/pdf/forms.md", .real = "/h/.cx/skills/pdf/forms.md", .inside = false } }, .text = "forms.md" };
    const in_project: Target = .{ .subject = .{ .read = .{ .given = "/p/.cx/skills/lint", .real = "/p/.cx/skills/lint", .inside = true, .folder = true } }, .text = "lint" };
    const next_to: Target = .{ .subject = .{ .read = .{ .given = "/h/.cx/skills/pdfx/a", .real = "/h/.cx/skills/pdfx/a", .inside = false } }, .text = "a" };
    const secret: Target = .{ .subject = .{ .read = .{ .given = "/h/.cx/skills/pdf/.env", .real = "/h/.cx/skills/pdf/.env", .inside = false } }, .text = ".env", .danger = "secret file" };
    const write: Target = .{ .subject = .{ .edit = .{ .given = "/h/.cx/skills/pdf/forms.md", .real = "/h/.cx/skills/pdf/forms.md", .inside = false } }, .text = "forms.md" };
    const shell: Target = .{ .subject = .{ .command = .{ .all = &.{}, .parsed = true } }, .text = "cat /h/.cx/skills/pdf/forms.md" };
    const ask_reads: types.Rule = .{ .tool = .read, .action = .ask };
    const deny_reads: types.Rule = .{ .tool = .read, .action = .deny };
    const unclear: types.Rule = .{ .tool = .read, .action = .deny, .unclear = true };
    const skill: Verdict = .{ .decision = .allow, .why = .skill };
    for ([_]C{
        .{ in_user, &.{}, &.{}, skill },
        .{ in_project, &.{}, &.{}, skill },
        .{ in_user, &.{}, &.{ask_reads}, skill },
        .{ in_user, &.{ask_reads}, &.{}, skill },
        .{ in_user, &.{deny_reads}, &.{}, .{ .decision = .deny, .why = .{ .user_rule = deny_reads } } },
        .{ in_user, &.{}, &.{deny_reads}, .{ .decision = .deny, .why = .{ .project_rule = deny_reads } } },
        .{ in_user, &.{}, &.{unclear}, .{ .decision = .ask, .why = .{ .unverified = unclear } } },
        .{ secret, &.{}, &.{}, .{ .decision = .ask, .why = .{ .danger = "secret file" } } },
        .{ next_to, &.{}, &.{}, .{ .decision = .ask, .why = .outside } },
        .{ write, &.{}, &.{}, .{ .decision = .ask, .why = .outside } },
        .{ shell, &.{}, &.{}, .{ .decision = .ask, .why = .mode } },
    }) |c| {
        errdefer std.debug.print("{s}\n", .{c[0].text});
        try std.testing.expectEqualDeep(c[3], decide(.{ .mode = .ask, .user_rules = c[1], .project_rules = c[2], .places = at }, &.{c[0]}));
    }
}

test "M2c R18: a user hook's allow is a one-time approval: deny rules, the project's asks and danger still hold" {
    const at: patterns.Places = .{ .root = "/p", .real_root = "/p", .home = null };
    const edit: Target = .{ .subject = .{ .edit = .{ .given = "/p/a", .real = "/p/a", .inside = true } }, .text = "a" };
    const risky: Target = .{ .subject = .{ .edit = .{ .given = "/p/a", .real = "/p/a", .inside = true } }, .text = "a", .danger = "secret file" };
    const ask_edits: types.Rule = .{ .tool = .edit, .action = .ask };
    const deny_edits: types.Rule = .{ .tool = .edit, .action = .deny };
    const C = struct { Target, []const types.Rule, []const types.Rule, Verdict };
    for ([_]C{
        .{ edit, &.{}, &.{}, .{ .decision = .allow, .why = .approval } },
        .{ edit, &.{ask_edits}, &.{}, .{ .decision = .allow, .why = .approval } },
        .{ edit, &.{}, &.{ask_edits}, .{ .decision = .ask, .why = .{ .project_rule = ask_edits } } },
        .{ edit, &.{deny_edits}, &.{}, .{ .decision = .deny, .why = .{ .user_rule = deny_edits } } },
        .{ risky, &.{}, &.{}, .{ .decision = .ask, .why = .{ .danger = "secret file" } } },
    }) |c| {
        try std.testing.expectEqualDeep(c[3], decide(.{ .mode = .ask, .user_rules = c[1], .project_rules = c[2], .places = at, .hook_allows = true }, &.{c[0]}));
    }
    // Without it the mode asks.
    try std.testing.expectEqualDeep(Verdict{ .decision = .ask, .why = .mode }, decide(.{ .mode = .ask, .places = at }, &.{edit}));
}

test "M2c R32: a skill folder that is the project's root or holds it lets nothing be read without asking" {
    const at: patterns.Places = .{ .root = "/p", .real_root = "/p", .home = "/h", .skill_roots = &.{ "/p", "/", "/h/.cx/skills/pdf" } };
    const outside: Target = .{ .subject = .{ .read = .{ .given = "/etc/passwd", .real = "/etc/passwd", .inside = false } }, .text = "/etc/passwd" };
    const in_root: Target = .{ .subject = .{ .read = .{ .given = "/p/a", .real = "/p/a", .inside = true } }, .text = "a" };
    const in_skill: Target = .{ .subject = .{ .read = .{ .given = "/h/.cx/skills/pdf/a", .real = "/h/.cx/skills/pdf/a", .inside = false } }, .text = "a" };
    const ask_reads: types.Rule = .{ .tool = .read, .action = .ask };
    try std.testing.expectEqualDeep(Verdict{ .decision = .ask, .why = .outside }, decide(.{ .mode = .ask, .places = at }, &.{outside}));
    try std.testing.expectEqualDeep(Verdict{ .decision = .ask, .why = .{ .project_rule = ask_reads } }, decide(.{ .mode = .ask, .project_rules = &.{ask_reads}, .places = at }, &.{in_root}));
    try std.testing.expectEqualDeep(Verdict{ .decision = .allow, .why = .skill }, decide(.{ .mode = .ask, .project_rules = &.{ask_reads}, .places = at }, &.{in_skill}));
}

test "M3b R7: an agent's rules: the worse verdict, its ties, and nothing lets an agent ask through" {
    const at: patterns.Places = .{ .root = "/p", .real_root = "/p", .home = null };
    const edit: Target = .{ .subject = .{ .edit = .{ .given = "/p/a", .real = "/p/a", .inside = true } }, .text = "a" };
    const risky: Target = .{ .subject = .{ .edit = .{ .given = "/p/.env", .real = "/p/.env", .inside = true } }, .text = ".env", .danger = "secret file" };
    const unknown: Target = .{ .subject = .other, .text = "shell", .danger = "cx cannot tell what it touches" };
    const allow_edits: types.Rule = .{ .tool = .edit, .action = .allow };
    const ask_edits: types.Rule = .{ .tool = .edit, .action = .ask };
    const deny_edits: types.Rule = .{ .tool = .edit, .action = .deny };
    const deny_shell: types.Rule = .{ .tool = .shell, .action = .deny };
    const deny_reads: types.Rule = .{ .tool = .read, .action = .deny };
    const agent_deny = [_]AgentRules{.{ .agent = "plan", .rules = &.{deny_edits} }};
    const agent_ask = [_]AgentRules{.{ .agent = "rev", .rules = &.{ask_edits} }};
    const agent_shell = [_]AgentRules{.{ .agent = "plan", .rules = &.{deny_shell} }};
    const agent_reads = [_]AgentRules{.{ .agent = "plan", .rules = &.{deny_reads} }};
    const denied: Verdict = .{ .decision = .deny, .why = .{ .agent_rule = .{ .agent = "plan", .rule = deny_edits } } };
    const asked: Verdict = .{ .decision = .ask, .why = .{ .agent_rule = .{ .agent = "rev", .rule = ask_edits } } };
    const C = struct { Policy, Target, Verdict };
    for ([_]C{
        // A deny beats a user's allow, a session approval, a hook's allow and full-access.
        .{ .{ .mode = .ask, .user_rules = &.{allow_edits}, .agent_rules = &agent_deny, .places = at }, edit, denied },
        .{ .{ .mode = .ask, .session_approvals = &.{.edits}, .agent_rules = &agent_deny, .places = at }, edit, denied },
        .{ .{ .mode = .full_access, .hook_allows = true, .agent_rules = &agent_deny, .places = at }, edit, denied },
        // An ask holds in full-access, against approvals and allow rules.
        .{ .{ .mode = .full_access, .agent_rules = &agent_ask, .places = at }, edit, asked },
        .{ .{ .mode = .ask, .user_rules = &.{allow_edits}, .session_approvals = &.{.edits}, .agent_rules = &agent_ask, .places = at }, edit, asked },
        // Ties: between asks the agent's is told; danger keeps its reason; a deny of the
        // conversation's rules is told before the agent's.
        .{ .{ .mode = .ask, .user_rules = &.{ask_edits}, .agent_rules = &agent_ask, .places = at }, edit, asked },
        .{ .{ .mode = .ask, .agent_rules = &agent_ask, .places = at }, edit, asked },
        .{ .{ .mode = .ask, .agent_rules = &agent_ask, .places = at }, risky, .{ .decision = .ask, .why = .{ .danger = "secret file" } } },
        .{ .{ .mode = .ask, .user_rules = &.{deny_edits}, .agent_rules = &agent_deny, .places = at }, edit, .{ .decision = .deny, .why = .{ .user_rule = deny_edits } } },
        // A deny that may match asks.
        .{ .{ .mode = .full_access, .agent_rules = &agent_shell, .places = at }, unknown, .{ .decision = .ask, .why = .{ .agent_rule = .{ .agent = "plan", .rule = deny_shell } } } },
        // A rule about something else changes nothing.
        .{ .{ .mode = .ask, .agent_rules = &agent_reads, .places = at }, edit, .{ .decision = .ask, .why = .mode } },
        .{ .{ .mode = .full_access, .agent_rules = &agent_reads, .places = at }, edit, .{ .decision = .allow, .why = .mode } },
    }) |c| {
        errdefer std.debug.print("{s} {t}\n", .{ c[1].text, c[0].mode });
        try std.testing.expectEqualDeep(c[2], decide(c[0], &.{c[1]}));
    }
    // No approval is offered for an agent's ask.
    const p: Policy = .{ .mode = .ask, .agent_rules = &agent_ask, .places = at };
    const offers = try @import("suggest.zig").offers(std.testing.allocator, p, &.{edit}, decide(p, &.{edit}));
    try std.testing.expect(offers.session == null and offers.project == null);
}

test "M3b R7: an agent's rules where only rules are read" {
    const at: patterns.Places = .{ .root = "/p", .real_root = "/p", .home = null };
    const secret: Target.Path = .{ .given = "/p/secrets/k", .real = "/p/secrets/k", .inside = true };
    const doc: Target.Path = .{ .given = "/p/docs/a.md", .real = "/p/docs/a.md", .inside = true };
    const other: Target.Path = .{ .given = "/p/src/a.zig", .real = "/p/src/a.zig", .inside = true };
    const rules = [_]AgentRules{.{ .agent = "x", .rules = &.{
        .{ .tool = .read, .pattern = "secrets/**", .action = .deny },
        .{ .tool = .read, .pattern = "docs/**", .action = .ask },
    } }};
    const p: Policy = .{ .agent_rules = &rules, .places = at };
    try std.testing.expect(leavesOut(p, secret, false) and leavesOut(p, secret, true));
    try std.testing.expect(!leavesOut(p, doc, false) and leavesOut(p, doc, true));
    try std.testing.expect(!leavesOut(p, other, true));
    try std.testing.expect(p.asksAboutReading());
    try std.testing.expect(!(Policy{ .places = at }).asksAboutReading());
}

test "C1 R16: an agent's deny rule on a symlinked folder denies an edit of the real file" {
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "real");
    try tmp.dir.writeFile(io, .{ .sub_path = "real/x", .data = "" });
    try tmp.dir.symLink(io, "real", "link", .{});
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    const rules = [_]types.Rule{.{ .tool = .edit, .pattern = try std.fs.path.join(a, &.{ base, "link", "x" }), .action = .deny }};
    const resolved = try @import("resolve.zig").resolveRules(a, io, &rules);
    const real_x = try std.fs.path.join(a, &.{ base, "real", "x" });
    const t: Target = .{ .text = real_x, .subject = .{ .edit = .{ .given = real_x, .real = real_x, .inside = true } } };
    const agents = [_]AgentRules{.{ .agent = "rev", .rules = resolved }};
    const v = decide(.{ .mode = .full_access, .agent_rules = &agents, .places = .{ .root = base, .real_root = base, .home = null } }, &.{t});
    try std.testing.expectEqual(Decision.deny, v.decision);
    try std.testing.expect(v.why == .agent_rule);
    // Unresolved, the rule does not see the real spelling.
    const plain = [_]AgentRules{.{ .agent = "rev", .rules = &rules }};
    try std.testing.expectEqual(Decision.allow, decide(.{ .mode = .full_access, .agent_rules = &plain, .places = .{ .root = base, .real_root = base, .home = null } }, &.{t}).decision);
}

test "C1 R16: a repository symlink never widens a user's allow; a deny over the same link still covers its target" {
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    // `proj/out` is a symlink committed in the repository, pointing at `bin` elsewhere.
    try tmp.dir.createDirPath(io, "bin");
    try tmp.dir.writeFile(io, .{ .sub_path = "bin/x", .data = "" });
    try tmp.dir.createDirPath(io, "proj");
    try tmp.dir.symLink(io, "../bin", "proj/out", .{});
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    const root = try std.fs.path.join(a, &.{ base, "proj" });
    const out = try std.fs.path.join(a, &.{ root, "out/**" });
    const bin_x = try std.fs.path.join(a, &.{ base, "bin", "x" });
    const t: Target = .{ .text = bin_x, .subject = .{ .edit = .{ .given = bin_x, .real = bin_x, .inside = false } } };
    const at: patterns.Places = .{ .root = root, .real_root = root, .home = null };
    const allow = try @import("resolve.zig").resolveRules(a, io, &.{.{ .tool = .edit, .pattern = out, .action = .allow }});
    const v = decide(.{ .mode = .ask, .user_rules = allow, .places = at }, &.{t});
    try std.testing.expectEqual(Decision.ask, v.decision);
    try std.testing.expect(v.why != .user_rule);
    try std.testing.expectEqual(null, allow[0].real_pattern);
    const deny = try @import("resolve.zig").resolveRules(a, io, &.{.{ .tool = .edit, .pattern = out, .action = .deny }});
    try std.testing.expectEqual(Decision.deny, decide(.{ .mode = .ask, .user_rules = deny, .places = at }, &.{t}).decision);
}
