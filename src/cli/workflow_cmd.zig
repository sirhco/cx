//! `cx workflow plan|sdd|tdd <file>` (M4b-1, M4b-2): reads and checks the plan, refuses what R5
//! before any worktree exists, sets the runtime up as `cx ask` does (R23), opens the workflow
//! session (R21) and hands over to `workflow.run`. Exit codes (R19): 0 all done, 1 a task or
//! the run failed, 2 the command was refused.
const std = @import("std");
const shared = @import("../shared/shared.zig");
const runtime = @import("../runtime/runtime.zig");
const config = @import("../config/config.zig");
const permissions = @import("../permissions/permissions.zig");
const skills = @import("../skills/skills.zig");
const subagent = @import("../subagent/subagent.zig");
const tools = @import("../tools/tools.zig");
const vcs = @import("../vcs/vcs.zig");
const workflow = @import("../workflow/workflow.zig");
const ask_cmd = @import("ask_cmd.zig");
const signals = @import("signals.zig");
const sinks = @import("sinks.zig");
const plan_file = workflow.plan_file;
const check = workflow.check;

pub const usage_text = "usage: cx workflow plan|sdd|tdd <file> [--dry-run] [--check \"<cmd>\" | --no-check] [--mode <mode>] [--yes | --auto] [--trust-project] [--model <p/m>]";
pub const no_check_text = "no check command: pass --check \"<cmd>\", set workflow.check in ~/.cx/config.jsonc, or pass --no-check";
pub const no_identity_text = "git has no author or committer identity: set user.name and user.email with git config";
pub const mode_ask_text = "the mode is ask and --yes was not given: the agents cannot edit files or run commands that would ask; pass --yes or another --mode";
/// M4b-2 R1.
pub const tdd_no_check_text = "cx workflow tdd needs a check: --no-check is not allowed";
/// M4b-2 R3.
pub const tdd_needs_check_text = "cx workflow tdd needs a check: pass --check \"<cmd>\" or set workflow.check";
/// M4b-2 R4.
pub const tdd_dry_check_text = "cx workflow tdd needs a check: a real run is refused";
pub const tdd_steps_text = "each task: test, red check, judge, commit, implement, green check and test guard, commit";

pub const Args = struct {
    engine: workflow.Engine = .plan,
    file: []const u8 = "",
    dry_run: bool = false,
    check: ?[]const u8 = null,
    no_check: bool = false,
    mode: ?permissions.Mode = null,
    /// `--yes` or `--auto`.
    yes: bool = false,
    trust_project: bool = false,
    model: ?[]const u8 = null,
    help: bool = false,
};

pub const ParseError = error{ MissingValue, UnknownFlag, ConflictingFlags, EmptyCheck, UnknownMode, MissingFile, ExtraArgument, UnknownEngine, TddNoCheck };

/// R1: argv after `workflow`.
pub fn parse(args: []const []const u8) ParseError!Args {
    var out: Args = .{};
    if (args.len > 0 and (eql(args[0], "--help") or eql(args[0], "-h"))) return .{ .help = true };
    if (args.len == 0) return error.UnknownEngine;
    out.engine = if (eql(args[0], "plan")) .plan else if (eql(args[0], "sdd")) .sdd else if (eql(args[0], "tdd")) .tdd else return error.UnknownEngine;
    var file: ?[]const u8 = null;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const x = args[i];
        if (eql(x, "--dry-run")) {
            out.dry_run = true;
        } else if (eql(x, "--no-check")) {
            out.no_check = true;
        } else if (eql(x, "--yes") or eql(x, "--auto")) {
            out.yes = true;
        } else if (eql(x, "--trust-project")) {
            out.trust_project = true;
        } else if (eql(x, "--help") or eql(x, "-h")) {
            out.help = true;
        } else if (eql(x, "--check") or eql(x, "--mode") or eql(x, "--model")) {
            i += 1;
            if (i == args.len) return error.MissingValue;
            const v = args[i];
            if (eql(x, "--check")) {
                if (v.len == 0) return error.EmptyCheck;
                out.check = v;
            } else if (eql(x, "--mode")) {
                out.mode = permissions.Mode.parse(v) orelse return error.UnknownMode;
            } else out.model = v;
        } else if (x.len > 1 and x[0] == '-') {
            return error.UnknownFlag;
        } else if (file == null) {
            file = x;
        } else return error.ExtraArgument;
    }
    if (out.check != null and out.no_check) return error.ConflictingFlags;
    if (out.help) return out;
    // M4b-2 R1.
    if (out.engine == .tdd and out.no_check) return error.TddNoCheck;
    out.file = file orelse return error.MissingFile;
    return out;
}

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

pub const Ctx = struct {
    /// Thread-safe (`agent.Turn.gpa`).
    gpa: std.mem.Allocator,
    io: std.Io,
    env: *const std.process.Environ.Map,
    /// Absolute.
    cwd: []const u8,
    /// R20: the SIGINT/SIGTERM/SIGHUP handlers (off in tests).
    handle_signals: bool,
    /// As in `ask_cmd.Ctx`: an MCP server left a stuck task, or a language server's client was
    /// left to a call (`Runtime.leaked`, C1 R33).
    mcp_leaked: ?*bool = null,
    /// Never set outside tests (M4b-2 R16): an agent the command takes as not defined, since no
    /// config can remove `general` or `explore`. `run` leaves it null.
    hide_agent: ?[]const u8 = null,
};

/// argv after `workflow`. Returns the exit code.
pub fn run(init: std.process.Init, args: []const []const u8, out: *std.Io.Writer, err: *std.Io.Writer) !u8 {
    const cwd = try shared.paths.cwdAlloc(init.gpa, init.io);
    defer init.gpa.free(cwd);
    var leaked = false;
    const result = runArgs(.{ .gpa = init.gpa, .io = init.io, .env = init.environ_map, .cwd = cwd, .handle_signals = true, .mcp_leaked = &leaked }, args, out, err);
    if (leaked) {
        // As `cx ask`: std's exit would join the stuck task's thread.
        const code = result catch 1;
        out.flush() catch {};
        err.flush() catch {};
        shared.process.killAll();
        std.process.exit(code);
    }
    return result;
}

/// `parse`, the usage errors (R1, exit 2), `--help`, and `execute`.
pub fn runArgs(ctx: Ctx, args: []const []const u8, out: *std.Io.Writer, err: *std.Io.Writer) !u8 {
    const a = parse(args) catch |e| {
        try err.writeAll(switch (e) {
            error.MissingValue => "cx: --check, --mode and --model need a value\n",
            error.UnknownFlag => "cx: unknown flag\n",
            error.ConflictingFlags => "cx: use --check or --no-check, not both\n",
            error.EmptyCheck => "cx: --check needs a command\n",
            error.UnknownMode => "cx: --mode must be ask, accept-edits, auto or full-access\n",
            error.MissingFile => "cx: the plan file is missing\n",
            error.ExtraArgument => "cx: one plan file only\n",
            error.UnknownEngine => "cx: the engine is plan, sdd or tdd\n",
            error.TddNoCheck => "cx: " ++ tdd_no_check_text ++ "\n",
        });
        try err.print("{s}\n", .{usage_text});
        return 2;
    };
    if (a.help) {
        try out.print("{s}\n", .{usage_text});
        return 0;
    }
    return execute(ctx, a, out, err);
}

/// R3: the plan file, read and parsed, or the refusal printed (null). M4b-2 R2: for `tdd`, a
/// file without task headings is one task.
fn readPlan(ctx: Ctx, ar: std.mem.Allocator, args: Args, err: *std.Io.Writer) !?workflow.Plan {
    const shown = try shared.sanitize.line(ar, args.file);
    const path = try std.fs.path.resolve(ar, &.{ ctx.cwd, args.file });
    const bytes = shared.regular_file.readAlloc(ctx.io, path, ar, plan_file.max_file_bytes + 1) catch |e| switch (e) {
        error.OutOfMemory, error.Canceled => |x| return x,
        error.StreamTooLong => {
            try err.print("cx: {s}: {s}\n", .{ shown, try plan_file.reasonText(ar, error.TooLarge, .{}) });
            return null;
        },
        else => {
            try err.print("cx: {s}: the plan file cannot be read ({t})\n", .{ shown, e });
            return null;
        },
    };
    var problem: plan_file.Problem = .{};
    const parsed = if (args.engine == .tdd) plan_file.parseWhole(ar, bytes, try stemAlloc(ar, args.file), &problem) else plan_file.parse(ar, bytes, &problem);
    return parsed catch |e| switch (e) {
        error.OutOfMemory => error.OutOfMemory,
        else => |x| {
            try err.print("cx: {s}: {s}\n", .{ shown, try plan_file.reasonText(ar, x, problem) });
            return null;
        },
    };
}

/// R6: the plan file's stem, in `ar` (a one-task plan's title points at it).
fn stemAlloc(ar: std.mem.Allocator, file: []const u8) error{OutOfMemory}![]const u8 {
    var buf: [vcs.names.max_len]u8 = undefined;
    return ar.dupe(u8, workflow.stemOf(&buf, file));
}

/// Prints `cx: <text>` made safe; R5's exit code.
fn refuse(ar: std.mem.Allocator, err: *std.Io.Writer, text: []const u8) !u8 {
    try err.print("cx: {s}\n", .{try shared.sanitize.line(ar, text)});
    return 2;
}

pub fn execute(ctx: Ctx, a: Args, out: *std.Io.Writer, err: *std.Io.Writer) !u8 {
    var arena = std.heap.ArenaAllocator.init(ctx.gpa);
    defer arena.deinit();
    const ar = arena.allocator();
    const plan = try readPlan(ctx, ar, a, err) orelse return 2;
    if (a.dry_run) return dryRun(ctx, ar, a, plan, out, err);
    var stem_buf: [vcs.names.max_len]u8 = undefined;
    const stem = workflow.stemOf(&stem_buf, a.file);

    const rt = runtime.Runtime.initWith(ctx.gpa, ctx.io, ctx.env, ctx.cwd, err) catch |e| {
        if (e == error.ConfigInvalid) return refuse(ar, err, config.lastError());
        try err.print("cx: could not start: {t}\n", .{e});
        return 1;
    };
    // C1 R33: as in `ask_cmd.execute`: a leaked runtime stays allocated. The shutdown `defer`
    // below runs first, so `rt.leaked()` is final here.
    defer if (!rt.leaked()) rt.deinit();
    // R5, before any worktree: the repository, its commit, the identity.
    var git: vcs.Git = .{ .gpa = ctx.gpa, .io = ctx.io, .env = ctx.env, .safe = tools.git_files.checkAt };
    var trees = vcs.Worktrees.open(ar, &git, rt.root) catch |e| switch (e) {
        error.OutOfMemory, error.Canceled => |x| return x,
        else => |x| return refuse(ar, err, whyOf(&git, x)),
    };
    const head = vcs.repo.head(&git, ar, rt.root) catch |e| switch (e) {
        error.OutOfMemory, error.Canceled => |x| return x,
        else => |x| return refuse(ar, err, whyOf(&git, x)),
    };
    if (head == null) return refuse(ar, err, vcs.worktrees.no_commit_text);
    const identity = vcs.repo.hasIdentity(&git, ar, rt.root) catch |e| switch (e) {
        error.OutOfMemory, error.Canceled => |x| return x,
        else => |x| return refuse(ar, err, whyOf(&git, x)),
    };
    if (!identity) return refuse(ar, err, no_identity_text);
    // The model: --model, config, CX_MODEL; ML R14: `vertex/<m>` as `google-cloud/<m>`.
    const model = try shared.model_ref.canonicalRef(ar, a.model orelse rt.cfg.model orelse nonEmpty(ctx.env.get("CX_MODEL")) orelse return refuse(ar, err, ask_cmd.no_model_text));
    // R11, R12: the check, and whether it may run.
    const trusted = a.trust_project or rt.trust_answer == true;
    var check_cmd: ?[]const u8 = null;
    if (!a.no_check) {
        const choice = check.choose(&git, ar, rt.root, a.check, rt.cfg.workflow.check) catch |e| switch (e) {
            error.OutOfMemory, error.Canceled => |x| return x,
            else => |x| return refuse(ar, err, whyOf(&git, x)),
        } orelse return refuse(ar, err, if (a.engine == .tdd) tdd_needs_check_text else no_check_text);
        if (!check.allowed(choice, trusted)) return refuse(ar, err, try check.untrustedText(ar, choice.cmd));
        check_cmd = choice.cmd;
    }
    // R5, R6, R16: every name the run needs.
    var names: std.ArrayList([]const u8) = .empty;
    try names.append(ar, try workflow.treeName(ar, stem, null));
    if (a.engine == .sdd) for (1..plan.tasks.len + 1) |i| try names.append(ar, try workflow.treeName(ar, stem, i));
    for (names.items) |n| {
        const free = trees.isFree(n) catch |e| switch (e) {
            error.OutOfMemory, error.Canceled => |x| return x,
            else => |x| return refuse(ar, err, whyOf(&git, x)),
        };
        if (!free) return refuse(ar, err, try std.fmt.allocPrint(ar, "the worktree {s} or its branch cx/{s} is taken: remove it with cx worktree remove {s}", .{ n, n, n }));
    }

    // R20: from here until the servers end, the first signal only cancels.
    if (ctx.handle_signals) signals.installCancelSignals(&rt.cancel);
    defer {
        rt.shutdownServers();
        if (ctx.mcp_leaked) |flag| flag.* = rt.leaked();
        if (ctx.handle_signals) signals.restoreCancelSignals();
    }
    // R22.
    if (a.mode) |m| rt.permissions.setMode(m);
    if (rt.permissions.getMode() == .ask and !a.yes) sinks.warning(err, mode_ask_text) catch {};
    // R23: as `cx ask`.
    rt.hooks.setProjectRuns(ctx.io, trusted);
    rt.lsp.setTrusted(rt.hooks.projectRuns(ctx.io));
    if (rt.hooks.hasProject() and !rt.hooks.projectRuns(ctx.io)) {
        var buf: [256]u8 = undefined;
        sinks.warning(err, ask_cmd.skippedLine(&buf, rt.hooks.project.len, rt.hooks.projectServers(), rt.hooks.projectLanguageServers())) catch {};
    }
    try rt.startMcp();
    ask_cmd.printMcpEvents(rt, err);
    var skill_set = try skills.find(ctx.gpa, ctx.io, rt.home, rt.root);
    defer skill_set.deinit();
    try rt.findAgents();
    for (try rt.agents.startLines(ar)) |l| sinks.warning(err, l) catch {};
    const waited = rt.mcp.waitStarting(&rt.cancel);
    ask_cmd.printMcpEvents(rt, err);
    waited catch |e| switch (e) {
        error.Canceled => return e,
        error.Cancelled => return cancelledStarting(err),
    };
    if (rt.cancel.load(.acquire)) return cancelledStarting(err);

    // M4b-2 R16: before the session, so that a refusal leaves none.
    if (missingAgent(ctx, rt)) |name| return refuseAgent(ar, err, name);
    // R21: the workflow session.
    var diag: runtime.conversation.Diag = .{};
    const conv = runtime.Conversation.open(&rt.store, rt.root, .{ .new = model }, &diag) catch |e| switch (e) {
        error.Reported => {
            try err.print("cx: {s}\n", .{diag.text});
            return 1;
        },
        else => |x| return x,
    };
    defer conv.close();
    conv.skills = &skill_set;
    const prompt = try std.fmt.allocPrint(ar, "workflow {s} {s}", .{ @tagName(a.engine), a.file });
    conv.updateMeta(model, "workflow", null, prompt) catch |e| {
        err.print("cx: warning: could not update the session meta: {t}\n", .{e}) catch {};
    };
    // R23: the registry of the session, MCP tools included.
    var tools_arena = std.heap.ArenaAllocator.init(ctx.gpa);
    defer tools_arena.deinit();
    const prepared = rt.prepareToolsFor(tools_arena.allocator(), conv, &rt.cancel) catch |e| switch (e) {
        error.Cancelled => return cancelledStarting(err),
        else => |x| return x,
    };
    ask_cmd.printMcpEvents(rt, err);
    if (prepared) |line| sinks.warning(err, line) catch {};

    var report: workflow.report.Report = .{ .io = ctx.io, .err = err };
    var shared_state: subagent.child_surface.Shared = undefined;
    var c: workflow.steps.Ctx = undefined;
    // `missingAgent` found both agents, so this should not fail; if it does, it refuses as R16 does.
    c.init(&shared_state, .{ .rt = rt, .conv = conv, .skills = &skill_set, .yes = a.yes, .model = model, .check = check_cmd, .report = &report }) catch |e| switch (e) {
        error.NoAgent => return refuseAgent(ar, err, if (rt.agents.get("general") == null) "general" else "explore"),
    };
    const outcome = try workflow.run(&c, a.engine, plan, .{ .stem = stem, .no_check = a.no_check, .out = out });
    // The tasks are over: their background jobs end now.
    rt.tool_state.shells.killRunning(ctx.io);
    ask_cmd.printMcpEvents(rt, err);
    return outcome.code;
}

/// R4: the tasks and the check line; M4b-2 R4: for `tdd`, the needs-a-check line when there is
/// no check, and the steps line. Only `git ls-tree` runs, and no runtime is made.
fn dryRun(ctx: Ctx, ar: std.mem.Allocator, a: Args, plan: workflow.Plan, out: *std.Io.Writer, err: *std.Io.Writer) !u8 {
    for (plan.tasks) |t| try out.print("{s}\n", .{try plan_file.preview(ar, t)});
    switch (try dryCheck(ctx, ar, a, out, err)) {
        .refused => return 2,
        .none => if (a.engine == .tdd) try out.print("{s}\n", .{tdd_dry_check_text}),
        .found => {},
    }
    if (a.engine == .tdd) try out.print("{s}\n", .{tdd_steps_text});
    return 0;
}

const DryCheck = enum { found, none, refused };

/// R4: the check line, and whether a check was found; `refused`: the config is not valid, and
/// the refusal is printed.
fn dryCheck(ctx: Ctx, ar: std.mem.Allocator, a: Args, out: *std.Io.Writer, err: *std.Io.Writer) !DryCheck {
    if (a.no_check) {
        try out.print("{s}\n", .{check.no_check_line});
        return .none;
    }
    var loaded = config.load(ctx.gpa, ctx.io, ctx.env, ctx.cwd) catch |e| {
        if (e != error.ConfigInvalid) return e;
        _ = try refuse(ar, err, config.lastError());
        return .refused;
    };
    defer loaded.deinit();
    const configured = loaded.value.workflow.check;
    const root = try shared.paths.projectRoot(ar, ctx.io, ctx.cwd);
    if (a.check == null and configured == null) {
        // Detection needs a repository; git is not asked whether there is one (R4).
        const dot_git = try std.fs.path.join(ar, &.{ root, ".git" });
        std.Io.Dir.cwd().access(ctx.io, dot_git, .{}) catch {
            try out.print("{s}\n", .{try check.lineText(ar, null, vcs.not_a_repository_text)});
            return .none;
        };
    }
    var git: vcs.Git = .{ .gpa = ctx.gpa, .io = ctx.io, .env = ctx.env, .safe = tools.git_files.checkAt };
    const choice = check.choose(&git, ar, root, a.check, configured) catch |e| switch (e) {
        error.OutOfMemory, error.Canceled => |x| return x,
        else => |x| {
            try out.print("{s}\n", .{try check.lineText(ar, null, whyOf(&git, x))});
            return .none;
        },
    };
    try out.print("{s}\n", .{try check.lineText(ar, choice, check.none_text)});
    return if (choice == null) .none else .found;
}

/// M4b-2 R16: the refusal when the agent `name` is not defined.
fn refuseAgent(ar: std.mem.Allocator, err: *std.Io.Writer, name: []const u8) !u8 {
    return refuse(ar, err, try std.fmt.allocPrint(ar, "the agent {s} is not defined: workflows need general and explore", .{name}));
}

/// M4b-2 R16: the first of `general` and `explore` that is not defined, or null.
fn missingAgent(ctx: Ctx, rt: *runtime.Runtime) ?[]const u8 {
    for ([_][]const u8{ "general", "explore" }) |name| {
        const hidden = if (ctx.hide_agent) |h| std.mem.eql(u8, h, name) else false;
        if (hidden or rt.agents.get(name) == null) return name;
    }
    return null;
}

/// What git said, or the error's name when it said nothing.
fn whyOf(git: *const vcs.Git, e: anyerror) []const u8 {
    return if (git.why.len > 0) git.why else @errorName(e);
}

fn nonEmpty(s: ?[]const u8) ?[]const u8 {
    const v = s orelse return null;
    return if (v.len == 0) null else v;
}

/// A signal while the servers started: no session was made.
fn cancelledStarting(err: *std.Io.Writer) u8 {
    err.writeAll("cx: cancelled while MCP servers started; no session was created\n") catch {};
    err.flush() catch {};
    return 1;
}
