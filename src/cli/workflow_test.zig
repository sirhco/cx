//! `cx workflow` (M4b-1 R1, R3–R5, R12, R19, R22) on a temp repository and the fake provider.
//! No network, no real `~/.cx`, no Keychain and no `~/.gitconfig` (`vcs.testing.TestRepo`).
const std = @import("std");
const vcs = @import("../vcs/vcs.zig");
const shared = @import("../shared/shared.zig");
const workflow = @import("../workflow/workflow.zig");
const cmd = @import("workflow_cmd.zig");
const ask_cmd = @import("ask_cmd.zig");
const session = @import("../session/session.zig");

const testing = std.testing;
const repeat = @import("fuzz_seed").repeat;

fn has(hay: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, hay, needle) != null;
}

const H = struct {
    repo: *vcs.testing.TestRepo,
    out: std.Io.Writer.Allocating,
    err: std.Io.Writer.Allocating,
    /// M4b-2 R16: an agent the command takes as not defined.
    hide: ?[]const u8,

    fn init(with_commit: bool, config_json: []const u8, script: []const u8) !*H {
        const h = try testing.allocator.create(H);
        errdefer testing.allocator.destroy(h);
        h.repo = try vcs.testing.TestRepo.init(with_commit);
        errdefer h.repo.deinit();
        try h.repo.sh(h.repo.root, "git config user.name a && git config user.email a@example.invalid");
        try h.repo.tmp.dir.createDirPath(testing.io, "home");
        try h.repo.tmp.dir.writeFile(testing.io, .{ .sub_path = "script.jsonl", .data = script });
        const env = &h.repo.env;
        try env.put("CX_HOME", try h.repo.path("home"));
        try env.put("CX_NO_KEYCHAIN", "1");
        try env.put("CX_FAKE_SCRIPT", try h.repo.path("script.jsonl"));
        try env.put("CX_FAKE_STATE", try h.repo.path("fake.state"));
        try env.put("CX_FAKE_LOG", try h.repo.path("fake.log"));
        try env.put("CX_CONFIG_CONTENT", config_json);
        h.out = .init(testing.allocator);
        h.err = .init(testing.allocator);
        h.hide = null;
        return h;
    }

    fn deinit(h: *H) void {
        h.out.deinit();
        h.err.deinit();
        h.repo.deinit();
        testing.allocator.destroy(h);
    }

    /// `cx workflow <args>` in the repository; its exit code.
    fn run(h: *H, args: []const []const u8) !u8 {
        return h.runIn(h.repo.root, args);
    }

    fn runIn(h: *H, cwd: []const u8, args: []const []const u8) !u8 {
        h.out.clearRetainingCapacity();
        h.err.clearRetainingCapacity();
        return cmd.runArgs(.{ .gpa = testing.allocator, .io = testing.io, .env = &h.repo.env, .cwd = cwd, .handle_signals = false, .hide_agent = h.hide }, args, &h.out.writer, &h.err.writer);
    }

    fn plan(h: *H, text: []const u8) !void {
        try h.repo.tmp.dir.writeFile(testing.io, .{ .sub_path = "repo/plan.md", .data = text });
    }

    fn noTrees(h: *H) !void {
        try testing.expect(!h.repo.exists("repo/.worktrees"));
        try testing.expect(!h.repo.exists("fake.log"));
    }

    /// The workflow sessions of the repository (children left out).
    fn sessions(h: *H) ![]const session.Summary {
        const ar = h.repo.arena.allocator();
        var store = session.Store.init(testing.allocator, testing.io, try h.repo.path("home"));
        return store.list(ar, try shared.paths.projectRoot(ar, testing.io, h.repo.root), 10);
    }

    fn meta(h: *H, id: []const u8) !session.Meta {
        const ar = h.repo.arena.allocator();
        var store = session.Store.init(testing.allocator, testing.io, try h.repo.path("home"));
        return (try store.childMeta(ar, try shared.paths.projectRoot(ar, testing.io, h.repo.root), id)).?;
    }
};

const one_task = "# P\n### Task 1: Look\nLook around.\n";

/// A folder in /tmp with `plan.md` (one task), for a run outside any repository: the test's
/// temporary folder is inside this repository's checkout (as in `worktree_cmd`'s test). Null,
/// and the test is skipped, when /tmp has a `.git` above it too. The caller deletes it.
const Outside = struct {
    sys_tmp: std.Io.Dir,
    name: []const u8,
    path: []const u8,

    fn make(a: std.mem.Allocator) !?Outside {
        const io = testing.io;
        var rnd: [8]u8 = undefined;
        io.random(&rnd);
        const name = try std.fmt.allocPrint(a, "cx-workflow-{x}", .{rnd});
        var sys_tmp = std.Io.Dir.openDirAbsolute(io, "/tmp", .{}) catch return null;
        try sys_tmp.createDirPath(io, name);
        const path = try sys_tmp.realPathFileAlloc(io, name, a);
        const o: Outside = .{ .sys_tmp = sys_tmp, .name = name, .path = path };
        if (!std.mem.eql(u8, try shared.paths.projectRoot(a, io, path), path)) {
            o.done();
            return null;
        }
        try sys_tmp.writeFile(io, .{ .sub_path = try std.fmt.allocPrint(a, "{s}/plan.md", .{name}), .data = one_task });
        return o;
    }

    fn done(o: Outside) void {
        o.sys_tmp.deleteTree(testing.io, o.name) catch {};
        o.sys_tmp.close(testing.io);
    }
};

test "M4b-1 R1: each flag parses; usage errors" {
    const a = try cmd.parse(&.{ "sdd", "p.md", "--dry-run", "--check", "make t", "--mode", "auto", "--auto", "--trust-project", "--model", "fake/x" });
    try testing.expectEqual(workflow.Engine.sdd, a.engine);
    try testing.expectEqualStrings("p.md", a.file);
    try testing.expect(a.dry_run and a.yes and a.trust_project and !a.no_check);
    try testing.expectEqualStrings("make t", a.check.?);
    try testing.expectEqualStrings("fake/x", a.model.?);
    try testing.expectEqual(@as(?@import("../permissions/permissions.zig").Mode, .auto), a.mode);
    try testing.expect((try cmd.parse(&.{ "plan", "--yes", "--no-check", "p.md" })).no_check);
    const Case = struct { args: []const []const u8, err: cmd.ParseError };
    for ([_]Case{
        .{ .args = &.{ "plan", "p.md", "--check", "x", "--no-check" }, .err = error.ConflictingFlags },
        .{ .args = &.{ "plan", "p.md", "--check", "" }, .err = error.EmptyCheck },
        .{ .args = &.{ "plan", "p.md", "--check" }, .err = error.MissingValue },
        .{ .args = &.{ "plan", "p.md", "--fast" }, .err = error.UnknownFlag },
        .{ .args = &.{ "plan", "p.md", "--mode", "wild" }, .err = error.UnknownMode },
        .{ .args = &.{"plan"}, .err = error.MissingFile },
        .{ .args = &.{ "plan", "a.md", "b.md" }, .err = error.ExtraArgument },
        .{ .args = &.{ "make", "p.md" }, .err = error.UnknownEngine },
        .{ .args = &.{}, .err = error.UnknownEngine },
    }) |c| try testing.expectError(c.err, cmd.parse(c.args));
}

test "M4b-1 R1, R19: usage errors exit 2" {
    const h = try H.init(true, "{\"model\":\"fake/m\"}", "");
    defer h.deinit();
    try testing.expectEqual(@as(u8, 2), try h.run(&.{ "plan", "plan.md", "--check", "x", "--no-check" }));
    try testing.expectEqualStrings("cx: use --check or --no-check, not both\n" ++ cmd.usage_text ++ "\n", h.err.written());
    try testing.expectEqual(@as(u8, 2), try h.run(&.{ "plan", "plan.md", "--check", "" }));
    try testing.expectEqualStrings("cx: --check needs a command\n" ++ cmd.usage_text ++ "\n", h.err.written());
    try testing.expectEqual(@as(u8, 0), try h.run(&.{"--help"}));
    try testing.expectEqualStrings(cmd.usage_text ++ "\n", h.out.written());
    try h.noTrees();
}

test "M4b-1 R3: plan files that are refused, with exit 2, before anything else" {
    const h = try H.init(true, "{\"model\":\"fake/m\"}", "");
    defer h.deinit();
    try testing.expectEqual(@as(u8, 2), try h.run(&.{ "plan", "nope.md", "--no-check" }));
    try testing.expectEqualStrings("cx: nope.md: the plan file cannot be read (FileNotFound)\n", h.err.written());
    try h.plan("# Just notes\n");
    try testing.expectEqual(@as(u8, 2), try h.run(&.{ "plan", "plan.md", "--no-check" }));
    try testing.expectEqualStrings("cx: plan.md: the plan has no task: a task starts with a line `### Task N: Title`\n", h.err.written());
    try h.plan("### Task 2: A\nx\n### Task 2: B\ny\n");
    try testing.expectEqual(@as(u8, 2), try h.run(&.{ "sdd", "plan.md", "--no-check" }));
    try testing.expectEqualStrings("cx: plan.md: task 2 is in the plan twice\n", h.err.written());
    const big = try testing.allocator.alloc(u8, workflow.plan_file.max_file_bytes + 1);
    defer testing.allocator.free(big);
    @memset(big, 'x');
    try h.plan(big);
    try testing.expectEqual(@as(u8, 2), try h.run(&.{ "plan", "plan.md", "--no-check" }));
    try testing.expectEqualStrings("cx: plan.md: the plan file is over 1 MiB\n", h.err.written());
    try h.repo.sh(h.repo.root, "mkdir dir.md");
    try testing.expectEqual(@as(u8, 2), try h.run(&.{ "plan", "dir.md", "--no-check" }));
    try testing.expectEqualStrings("cx: dir.md: the plan file cannot be read (IsDir)\n", h.err.written());
    try h.noTrees();
}

test "M4b-1 R4, R11, R12: --dry-run lists the tasks and the check; it runs no model and makes no session or worktree" {
    const h = try H.init(true, "{\"model\":\"fake/m\"}", "");
    defer h.deinit();
    try h.repo.sh(h.repo.root, "echo > build.zig && git add build.zig && git commit -qm b");
    try h.plan("Intro.\n### Task 1: First\n\n  Do one.\nMore.\n### Task 2\nDo two.\n### Task 3: Third\n" ++ repeat("y", 100) ++ "\n");
    try testing.expectEqual(@as(u8, 0), try h.run(&.{ "sdd", "plan.md", "--dry-run" }));
    try testing.expectEqualStrings(
        "task 1: First (2 lines): Do one.\n" ++
            "task 2: (no title) (1 line): Do two.\n" ++
            "task 3: Third (1 line): " ++ repeat("y", 79) ++ "…\n" ++
            "check: zig build test (detected from build.zig) (needs a trusted project: a stored yes or --trust-project)\n",
        h.out.written(),
    );
    try testing.expectEqualStrings("", h.err.written());
    try testing.expectEqual(@as(u8, 0), try h.run(&.{ "plan", "plan.md", "--dry-run", "--no-check" }));
    try testing.expect(std.mem.endsWith(u8, h.out.written(), "\ncheck: none (--no-check)\n"));
    try testing.expectEqual(@as(u8, 0), try h.run(&.{ "plan", "plan.md", "--dry-run", "--check", "make t" }));
    try testing.expect(std.mem.endsWith(u8, h.out.written(), "\ncheck: make t (from --check)\n"));
    try h.noTrees();
    try testing.expect(!h.repo.exists("home/sessions"));
}

test "M4b-1 R4, R5: outside a repository, --dry-run says why there is no check and a run is refused" {
    const h = try H.init(true, "{\"model\":\"fake/m\"}", "");
    defer h.deinit();
    const o = try Outside.make(h.repo.arena.allocator()) orelse return error.SkipZigTest;
    defer o.done();
    try testing.expectEqual(@as(u8, 0), try h.runIn(o.path, &.{ "plan", "plan.md", "--dry-run" }));
    try testing.expectEqualStrings("task 1: Look (1 line): Look around.\ncheck: none: not in a git repository\n", h.out.written());
    try testing.expectEqual(@as(u8, 2), try h.runIn(o.path, &.{ "plan", "plan.md", "--no-check" }));
    try testing.expectEqualStrings("cx: not in a git repository\n", h.err.written());
    var it = (try o.sys_tmp.openDir(testing.io, o.name, .{ .iterate = true }));
    defer it.close(testing.io);
    var walk = it.iterate();
    try testing.expectEqualStrings("plan.md", (try walk.next(testing.io)).?.name);
    try testing.expectEqual(null, try walk.next(testing.io));
}

test "M4b-1 R5, R12: each refusal in a repository, in order, with exit 2 and no worktree" {
    {
        const h = try H.init(false, "{\"model\":\"fake/m\"}", "");
        defer h.deinit();
        try h.plan(one_task);
        try testing.expectEqual(@as(u8, 2), try h.run(&.{ "plan", "plan.md", "--no-check" }));
        try testing.expectEqualStrings("cx: " ++ vcs.worktrees.no_commit_text ++ "\n", h.err.written());
        try h.noTrees();
    }
    {
        const h = try H.init(true, "{\"model\":\"fake/m\"}", "");
        defer h.deinit();
        try h.repo.sh(h.repo.root, "git config --unset user.name && git config --unset user.email");
        for ([_][2][]const u8{ .{ "GIT_CONFIG_COUNT", "1" }, .{ "GIT_CONFIG_KEY_0", "user.useConfigOnly" }, .{ "GIT_CONFIG_VALUE_0", "true" } }) |kv| try h.repo.env.put(kv[0], kv[1]);
        try h.plan(one_task);
        try testing.expectEqual(@as(u8, 2), try h.run(&.{ "plan", "plan.md", "--no-check" }));
        try testing.expectEqualStrings("cx: " ++ cmd.no_identity_text ++ "\n", h.err.written());
        try h.noTrees();
    }
    const h = try H.init(true, "{}", "");
    defer h.deinit();
    try h.plan(one_task);
    try testing.expectEqual(@as(u8, 2), try h.run(&.{ "plan", "plan.md", "--no-check" }));
    try testing.expectEqualStrings("cx: " ++ ask_cmd.no_model_text ++ "\n", h.err.written());
    try testing.expectEqual(@as(u8, 2), try h.run(&.{ "plan", "plan.md", "--model", "fake/m" }));
    try testing.expectEqualStrings("cx: " ++ cmd.no_check_text ++ "\n", h.err.written());
    try h.repo.sh(h.repo.root, "echo > go.mod && git add go.mod && git commit -qm g");
    try testing.expectEqual(@as(u8, 2), try h.run(&.{ "plan", "plan.md", "--model", "fake/m" }));
    try testing.expectEqualStrings("cx: the check `go test ./...` was detected from the project's files and runs its code: pass --check \"go test ./...\" to run it, or --trust-project\n", h.err.written());
    // A one-task sdd run needs wf-plan and wf-plan-t1 only; a two-task one also wf-plan-t2.
    try h.repo.sh(h.repo.root, "git branch cx/wf-plan-t2");
    try h.plan("### Task 1: A\na\n### Task 2: B\nb\n");
    try testing.expectEqual(@as(u8, 2), try h.run(&.{ "sdd", "plan.md", "--model", "fake/m", "--no-check" }));
    try testing.expectEqualStrings("cx: the worktree wf-plan-t2 or its branch cx/wf-plan-t2 is taken: remove it with cx worktree remove wf-plan-t2\n", h.err.written());
    try h.noTrees();
    try h.repo.sh(h.repo.root, "git branch cx/wf-plan");
    try testing.expectEqual(@as(u8, 2), try h.run(&.{ "plan", "plan.md", "--model", "fake/m", "--no-check" }));
    try testing.expectEqualStrings("cx: the worktree wf-plan or its branch cx/wf-plan is taken: remove it with cx worktree remove wf-plan\n", h.err.written());
    try h.noTrees();
}

test "M4b-1 R21, R22: mode ask without --yes warns once; the run, its table and its session" {
    const h = try H.init(true, "{\"model\":\"fake/m\"}", "{\"match\":\"Implement task 1 of\",\"text\":\"{\\\"status\\\": \\\"DONE\\\"}\"}\n");
    defer h.deinit();
    try h.plan(one_task);
    try testing.expectEqual(@as(u8, 0), try h.run(&.{ "plan", "plan.md", "--no-check", "--mode", "ask" }));
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, h.err.written(), "cx: warning: " ++ cmd.mode_ask_text ++ "\n"));
    try testing.expect(std.mem.startsWith(u8, h.out.written(), "workflow plan: 1 of 1 tasks done; branch cx/wf-plan; worktree "));
    try testing.expect(has(h.out.written(), "; no check\n 1  DONE "));
    try testing.expect(h.repo.exists("repo/.worktrees/wf-plan"));
}

test "M4b-1 R22: with --yes there is no warning" {
    const h = try H.init(true, "{\"model\":\"fake/m\"}", "{\"match\":\"Implement task 1 of\",\"text\":\"{\\\"status\\\": \\\"DONE\\\"}\"}\n");
    defer h.deinit();
    try h.plan(one_task);
    try testing.expectEqual(@as(u8, 0), try h.run(&.{ "plan", "plan.md", "--no-check", "--yes" }));
    try testing.expect(!has(h.err.written(), cmd.mode_ask_text));
}

test "M4b-2 R1: tdd takes every flag but --no-check; the usage errors and their texts" {
    const a = try cmd.parse(&.{ "tdd", "p.md", "--dry-run", "--check", "make t", "--mode", "auto", "--auto", "--trust-project", "--model", "fake/x" });
    try testing.expectEqual(workflow.Engine.tdd, a.engine);
    try testing.expectEqualStrings("p.md", a.file);
    try testing.expect(a.dry_run and a.yes and a.trust_project);
    try testing.expectEqualStrings("make t", a.check.?);
    try testing.expectEqualStrings("fake/x", a.model.?);
    try testing.expectEqual(workflow.Engine.tdd, (try cmd.parse(&.{ "tdd", "--yes", "p.md" })).engine);
    try testing.expectError(error.TddNoCheck, cmd.parse(&.{ "tdd", "p.md", "--no-check" }));
    try testing.expect((try cmd.parse(&.{ "tdd", "--no-check", "--help" })).help);
    try testing.expectError(error.ConflictingFlags, cmd.parse(&.{ "tdd", "p.md", "--check", "x", "--no-check" }));
    const h = try H.init(true, "{\"model\":\"fake/m\"}", "");
    defer h.deinit();
    try testing.expectEqual(@as(u8, 2), try h.run(&.{ "tdd", "plan.md", "--no-check" }));
    try testing.expectEqualStrings("cx: " ++ cmd.tdd_no_check_text ++ "\n" ++ cmd.usage_text ++ "\n", h.err.written());
    try testing.expectEqual(@as(u8, 2), try h.run(&.{ "bdd", "plan.md" }));
    try testing.expectEqualStrings("cx: the engine is plan, sdd or tdd\n" ++ cmd.usage_text ++ "\n", h.err.written());
    try testing.expect(std.mem.startsWith(u8, cmd.usage_text, "usage: cx workflow plan|sdd|tdd <file> "));
    try h.noTrees();
}

test "M4b-2 R3: tdd with no check is refused with exit 2 and no worktree; a detected check needs trust" {
    const h = try H.init(true, "{\"model\":\"fake/m\"}", "");
    defer h.deinit();
    try h.plan(one_task);
    try testing.expectEqual(@as(u8, 2), try h.run(&.{ "tdd", "plan.md", "--yes" }));
    try testing.expectEqualStrings("cx: " ++ cmd.tdd_needs_check_text ++ "\n", h.err.written());
    try h.noTrees();
    try h.repo.sh(h.repo.root, "echo > go.mod && git add go.mod && git commit -qm g");
    try testing.expectEqual(@as(u8, 2), try h.run(&.{ "tdd", "plan.md", "--yes" }));
    try testing.expectEqualStrings("cx: the check `go test ./...` was detected from the project's files and runs its code: pass --check \"go test ./...\" to run it, or --trust-project\n", h.err.written());
    try h.noTrees();
}

test "M4b-2 R2, R4: tdd --dry-run: the task, the check, the needs-a-check line when there is none, the steps line; exit 0" {
    const h = try H.init(true, "{\"model\":\"fake/m\"}", "");
    defer h.deinit();
    try h.plan(one_task);
    try testing.expectEqual(@as(u8, 0), try h.run(&.{ "tdd", "plan.md", "--dry-run" }));
    try testing.expectEqualStrings("task 1: Look (1 line): Look around.\ncheck: none: " ++ workflow.check.none_text ++ "\n" ++ cmd.tdd_dry_check_text ++ "\n" ++ cmd.tdd_steps_text ++ "\n", h.out.written());
    // R2: a file without headings is one task for tdd, and no task for plan.
    try h.plan("# Greet\nSay hello.\n");
    try testing.expectEqual(@as(u8, 0), try h.run(&.{ "tdd", "plan.md", "--dry-run", "--check", "true" }));
    try testing.expectEqualStrings("task 1: Greet (2 lines): # Greet\ncheck: true (from --check)\n" ++ cmd.tdd_steps_text ++ "\n", h.out.written());
    try testing.expectEqual(@as(u8, 2), try h.run(&.{ "plan", "plan.md", "--dry-run", "--check", "true" }));
    try testing.expectEqualStrings("cx: plan.md: the plan has no task: a task starts with a line `### Task N: Title`\n", h.err.written());
    // Without a `# ` line, the title is the stem.
    try h.plan("Say hello.\n");
    try testing.expectEqual(@as(u8, 0), try h.run(&.{ "tdd", "plan.md", "--dry-run", "--check", "true" }));
    try testing.expect(std.mem.startsWith(u8, h.out.written(), "task 1: plan (1 line): Say hello.\n"));
    try h.noTrees();
    try testing.expect(!h.repo.exists("home/sessions"));
}

const tdd_script =
    "{\"match\":\"Test task 1 of\",\"tool_calls\":[{\"name\":\"write\",\"args\":{\"path\":\"greet_test.txt\",\"content\":\"expects hello\"}}]}\n" ++
    "{\"match\":\"Test task 1 of\",\"text\":\"{\\\"status\\\": \\\"DONE\\\"}\"}\n" ++
    "{\"match\":\"Judge task 1 of\",\"text\":\"{\\\"approved\\\": true, \\\"findings\\\": []}\"}\n" ++
    "{\"match\":\"Implement task 1 of\",\"tool_calls\":[{\"name\":\"write\",\"args\":{\"path\":\"greet.txt\",\"content\":\"hello\"}}]}\n" ++
    "{\"match\":\"Implement task 1 of\",\"text\":\"{\\\"status\\\": \\\"DONE\\\"}\"}\n";

/// Passes before the test exists, fails once it does, passes once the greeting exists.
const tdd_check = "test ! -f greet_test.txt || test -f greet.txt";

test "M4b-2 R12, R14: a tdd run exits 0; its session is titled workflow tdd <file> and runs the agent workflow" {
    const h = try H.init(true, "{\"model\":\"fake/m\"}", tdd_script);
    defer h.deinit();
    try h.plan("# Greet\nWrite greet.txt with hello.\n");
    try testing.expectEqual(@as(u8, 0), try h.run(&.{ "tdd", "plan.md", "--yes", "--check", tdd_check }));
    try testing.expect(std.mem.startsWith(u8, h.out.written(), "workflow tdd: 1 of 1 tasks done; branch cx/wf-plan; worktree "));
    try testing.expect(has(h.out.written(), " 1  DONE                2 commit(s)  Greet\n"));
    const listed = try h.sessions();
    try testing.expectEqual(@as(usize, 1), listed.len);
    try testing.expectEqualStrings("workflow tdd plan.md", listed[0].title);
    try testing.expectEqualStrings("workflow", (try h.meta(listed[0].id)).agent);
}

test "M4b-2 R16: a workflow without general or explore is refused before its session, with exit 2" {
    for ([_][]const u8{ "general", "explore" }) |name| {
        const h = try H.init(true, "{\"model\":\"fake/m\"}", "");
        defer h.deinit();
        try h.plan(one_task);
        h.hide = name;
        try testing.expectEqual(@as(u8, 2), try h.run(&.{ "plan", "plan.md", "--no-check", "--yes" }));
        try testing.expectEqualStrings(try std.fmt.allocPrint(h.repo.arena.allocator(), "cx: the agent {s} is not defined: workflows need general and explore\n", .{name}), h.err.written());
        try testing.expectEqual(@as(usize, 0), (try h.sessions()).len);
        try h.noTrees();
    }
}
