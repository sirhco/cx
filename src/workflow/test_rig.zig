//! The engine tests' rig (M4b-1): a temp repository with one commit and an identity in its own
//! config (`vcs.Git` drops `GIT_AUTHOR_*`), the fake provider, a `Runtime` on the repository,
//! the workflow session, its tools and a `steps.Ctx`. Nothing outside the temp folder is used.
const std = @import("std");
const runtime = @import("../runtime/runtime.zig");
const subagent = @import("../subagent/subagent.zig");
const permissions = @import("../permissions/permissions.zig");
const vcs = @import("../vcs/vcs.zig");
const report = @import("report.zig");
const steps = @import("steps.zig");
const workflow = @import("workflow.zig");
const plan_file = @import("plan_file.zig");

pub const Options = struct {
    script: []const u8,
    config: []const u8 = "{\"model\":\"fake/m\"}",
    check: ?[]const u8 = null,
    yes: bool = true,
    mode: ?permissions.Mode = null,
    /// More environment, such as a provider key.
    env: []const [2][]const u8 = &.{},
};

/// A request in the fake provider's log.
pub const Request = struct { model: []const u8 = "", tools: []const []const u8 = &.{}, last_user: []const u8 = "" };

pub const Rig = struct {
    repo: *vcs.testing.TestRepo,
    rt: *runtime.Runtime,
    conv: *runtime.Conversation,
    out: std.Io.Writer.Allocating,
    err: std.Io.Writer.Allocating,
    warn: std.Io.Writer.Allocating,
    rep: report.Report,
    shared_state: subagent.child_surface.Shared,
    ctx: steps.Ctx,
    tools_arena: std.heap.ArenaAllocator,
    canceller: ?std.Io.Future(void) = null,
    /// `cancelAt`'s writer under the report.
    cancel_on: CancelOn = undefined,

    pub fn init(o: Options) !*Rig {
        const gpa = std.testing.allocator;
        const io = std.testing.io;
        const r = try gpa.create(Rig);
        errdefer gpa.destroy(r);
        r.canceller = null;
        r.repo = try vcs.testing.TestRepo.init(true);
        errdefer r.repo.deinit();
        const ar = r.repo.arena.allocator();
        try r.repo.sh(r.repo.root, "git config user.name a && git config user.email a@example.invalid");
        try r.repo.tmp.dir.createDirPath(io, "home");
        try r.repo.tmp.dir.writeFile(io, .{ .sub_path = "script.jsonl", .data = o.script });
        const base = r.repo.base;
        const env = &r.repo.env;
        try env.put("CX_HOME", try std.fs.path.join(ar, &.{ base, "home" }));
        try env.put("CX_NO_KEYCHAIN", "1");
        try env.put("CX_FAKE_SCRIPT", try std.fs.path.join(ar, &.{ base, "script.jsonl" }));
        try env.put("CX_FAKE_STATE", try std.fs.path.join(ar, &.{ base, "fake.state" }));
        try env.put("CX_FAKE_LOG", try std.fs.path.join(ar, &.{ base, "fake.log" }));
        try env.put("CX_CONFIG_CONTENT", o.config);
        for (o.env) |kv| try env.put(kv[0], kv[1]);
        r.out = .init(gpa);
        errdefer r.out.deinit();
        r.err = .init(gpa);
        errdefer r.err.deinit();
        r.warn = .init(gpa);
        errdefer r.warn.deinit();
        r.rt = try runtime.Runtime.initWith(gpa, io, env, r.repo.root, &r.warn.writer);
        errdefer r.rt.deinit();
        if (o.mode) |m| r.rt.permissions.setMode(m);
        try r.rt.findAgents();
        var diag: runtime.conversation.Diag = .{};
        r.conv = try runtime.Conversation.open(&r.rt.store, r.rt.root, .{ .new = "fake/m" }, &diag);
        errdefer r.conv.close();
        try r.conv.updateMeta("fake/m", "workflow", null, "workflow plan plan.md");
        r.tools_arena = .init(gpa);
        errdefer r.tools_arena.deinit();
        _ = try r.rt.prepareToolsFor(r.tools_arena.allocator(), r.conv, &r.rt.cancel);
        r.rep = .{ .io = io, .err = &r.err.writer };
        try r.ctx.init(&r.shared_state, .{ .rt = r.rt, .conv = r.conv, .yes = o.yes, .model = "fake/m", .check = o.check, .report = &r.rep });
        return r;
    }

    pub fn deinit(r: *Rig) void {
        const gpa = std.testing.allocator;
        if (r.canceller) |*f| f.await(std.testing.io);
        r.conv.close();
        r.tools_arena.deinit();
        r.rt.shutdownServers();
        r.rt.deinit();
        r.warn.deinit();
        r.err.deinit();
        r.out.deinit();
        r.repo.deinit();
        gpa.destroy(r);
    }

    pub fn a(r: *Rig) std.mem.Allocator {
        return r.repo.arena.allocator();
    }

    /// `workflow.run` of the plan text with the stem `plan`; its exit code. `tdd` reads the plan
    /// as the command does, a file without headings as one task (M4b-2 R2).
    pub fn run(r: *Rig, engine: workflow.Engine, plan_text: []const u8) !u8 {
        var problem: plan_file.Problem = .{};
        const plan = if (engine == .tdd) try plan_file.parseWhole(r.a(), plan_text, "plan", &problem) else try plan_file.parse(r.a(), plan_text, &problem);
        return (try workflow.run(&r.ctx, engine, plan, .{ .stem = "plan", .no_check = r.ctx.check == null, .out = &r.out.writer })).code;
    }

    pub fn stdout(r: *Rig) []const u8 {
        return r.out.written();
    }

    pub fn stderr(r: *Rig) []const u8 {
        return r.err.written();
    }

    /// A worktree `name` from `HEAD`, as `workflow.run` makes them.
    pub fn tree(r: *Rig, name: []const u8) !steps.Tree {
        const ar = r.a();
        var g = r.ctx.git();
        var w = try vcs.Worktrees.open(ar, &g, r.rt.root);
        const head = (try vcs.repo.head(&g, ar, r.rt.root)).?;
        return r.ctx.treeOf(ar, try w.createExact(name, head), head);
    }

    /// The fake log's requests whose last user message holds `needle`.
    pub fn requests(r: *Rig, needle: []const u8) ![]const Request {
        const ar = r.a();
        const log = r.repo.tmp.dir.readFileAlloc(std.testing.io, "fake.log", ar, .limited(16 << 20)) catch |e| switch (e) {
            error.FileNotFound => return &.{},
            else => return e,
        };
        var out: std.ArrayList(Request) = .empty;
        var lines = std.mem.tokenizeScalar(u8, log, '\n');
        while (lines.next()) |l| {
            const q = try std.json.parseFromSliceLeaky(Request, ar, l, .{ .ignore_unknown_fields = true });
            if (std.mem.indexOf(u8, q.last_user, needle) != null) try out.append(ar, q);
        }
        return out.items;
    }

    /// Sets the runtime's cancel flag, as SIGINT would, once every file of `names` (paths in the
    /// temp folder, such as `repo/.worktrees/wf-plan/turning`) is there, or after 30 s. A turn
    /// or a check makes one in its tree with `touch <name>`.
    pub fn cancelWhen(r: *Rig, names: []const []const u8) !void {
        r.canceller = try std.testing.io.concurrent(cancelLater, .{ r.repo.tmp.dir, names, &r.rt.cancel });
    }

    /// Returns once every file of `names` is there; fails after 30 s.
    pub fn waitFor(r: *Rig, names: []const []const u8) !void {
        if (!waitAll(r.repo.tmp.dir, names)) return error.Timeout;
    }

    /// Sets the runtime's cancel flag, as SIGINT would, the moment stderr holds `line`: the
    /// cancel lands right after that progress line, before the next step (M4b-2 R13, R18).
    pub fn cancelAt(r: *Rig, line: []const u8) void {
        r.cancel_on = .{ .to = &r.err, .line = line, .flag = &r.rt.cancel };
        r.rep.err = &r.cancel_on.writer;
    }

    /// M4b-2: the run's check: a script whose k-th run is `pattern[k-1]`: `p` passes, `f` fails
    /// with `FAIL: run k: greet is not defined`, `t` sleeps 30 s (for a timeout), `c` makes
    /// `checking` in the temp folder and sleeps 30 s (for a cancel); past the end it fails. Its
    /// counter is in the temp folder, outside the repository, so `git add -A` never stages it.
    pub fn checkSequence(r: *Rig, pattern: []const u8) !void {
        const ar = r.a();
        const base = r.repo.base;
        const script = try std.fmt.allocPrint(ar,
            \\n=$(cat '{s}/check.count' 2>/dev/null || echo 0)
            \\n=$((n + 1))
            \\echo "$n" > '{s}/check.count'
            \\case "$(printf '%s' '{s}' | cut -c "$n")" in
            \\p) echo "run $n: ok"; exit 0 ;;
            \\t) sleep 30; exit 1 ;;
            \\c) touch '{s}/checking'; sleep 30; exit 1 ;;
            \\*) echo "FAIL: run $n: greet is not defined"; exit 1 ;;
            \\esac
            \\
        , .{ base, base, pattern, base });
        try r.repo.tmp.dir.writeFile(std.testing.io, .{ .sub_path = "check.sh", .data = script });
        r.ctx.check = try std.fmt.allocPrint(ar, "/bin/sh '{s}/check.sh'", .{base});
    }
};

/// A writer onto `to` whose every write is a `std.Io` cancellation point, as a write to stderr
/// is: a pending cancel is taken by it, and the write fails.
pub const CancelPoint = struct {
    io: std.Io,
    to: *std.Io.Writer,
    writer: std.Io.Writer = .{ .vtable = &.{ .drain = drain }, .buffer = &.{} },

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const p: *CancelPoint = @alignCast(@fieldParentPtr("writer", w));
        p.io.checkCancel() catch return error.WriteFailed;
        return p.to.writeSplat(data, splat);
    }
};

/// A writer onto `to` that sets `flag` once `to` holds `line` (`Rig.cancelAt`).
pub const CancelOn = struct {
    to: *std.Io.Writer.Allocating,
    line: []const u8,
    flag: *std.atomic.Value(bool),
    writer: std.Io.Writer = .{ .vtable = &.{ .drain = drain }, .buffer = &.{} },

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const p: *CancelOn = @alignCast(@fieldParentPtr("writer", w));
        const n = try p.to.writer.writeSplat(data, splat);
        if (std.mem.indexOf(u8, p.to.written(), p.line) != null) p.flag.store(true, .release);
        return n;
    }
};

fn waitAll(dir: std.Io.Dir, names: []const []const u8) bool {
    const io = std.testing.io;
    var waited: u32 = 0;
    while (waited < 3000) : (waited += 1) {
        const all = for (names) |n| {
            dir.access(io, n, .{}) catch break false;
        } else true;
        if (all) return true;
        io.sleep(.fromMilliseconds(10), .awake) catch return false;
    }
    return false;
}

fn cancelLater(dir: std.Io.Dir, names: []const []const u8, flag: *std.atomic.Value(bool)) void {
    _ = waitAll(dir, names);
    flag.store(true, .release);
}

/// The fake step of the turn whose prompt holds `match`: a `write` of `path`.
pub inline fn writes(comptime match: []const u8, comptime path: []const u8, comptime content: []const u8) []const u8 {
    return "{\"match\":\"" ++ match ++ "\",\"tool_calls\":[{\"name\":\"write\",\"args\":{\"path\":\"" ++ path ++ "\",\"content\":\"" ++ content ++ "\"}}]}\n";
}

/// A `shell` call of `command` (no `"` or `\` in it).
pub inline fn runs(comptime match: []const u8, comptime command: []const u8) []const u8 {
    return "{\"match\":\"" ++ match ++ "\",\"tool_calls\":[{\"name\":\"shell\",\"args\":{\"command\":\"" ++ command ++ "\"}}]}\n";
}

/// A final text that ends with the status line `{"status": "<status>"}`.
pub inline fn says(comptime match: []const u8, comptime status: []const u8) []const u8 {
    return "{\"match\":\"" ++ match ++ "\",\"text\":\"Done.\\n{\\\"status\\\": \\\"" ++ status ++ "\\\"}\"}\n";
}

/// A final text with an approving verdict.
pub inline fn approves(comptime match: []const u8) []const u8 {
    return "{\"match\":\"" ++ match ++ "\",\"text\":\"Fine.\\n{\\\"approved\\\": true, \\\"findings\\\": []}\"}\n";
}

/// A final text with a verdict that does not approve, for one finding.
pub inline fn rejects(comptime match: []const u8, comptime finding: []const u8) []const u8 {
    return "{\"match\":\"" ++ match ++ "\",\"text\":\"No.\\n{\\\"approved\\\": false, \\\"findings\\\": [\\\"" ++ finding ++ "\\\"]}\"}\n";
}
