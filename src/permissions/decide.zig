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

    /// Whether a rule needs to know what a command reads.
    pub fn asksAboutReading(p: Policy) bool {
        for ([_][]const types.Rule{ p.user_rules, p.project_rules }) |rules| for (rules) |r| {
            if (patterns.aboutReading(r)) return true;
        };
        return false;
    }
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
