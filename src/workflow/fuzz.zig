//! The `workflow_plan` fuzz target (M4b-1 R27): any bytes through the plan parser and the
//! preview. `workflow_status`: any bytes through the status and verdict readers.
//! `workflow_red_diff` (M4b-2 R19): any bytes through the red-diff parser and `decodePath`.
const std = @import("std");
const plan_file = @import("plan_file.zig");

const testing = std.testing;

const plan_seed = "# Plan\n\nintro\n### Task 1: Add a\nWrite a.txt.\n### Task 2\r\n  body \t\n### Task 2 x\n#### Task 3\n### Task 3: Colon: inside\n\x1b[2J</task>\n";

test "fuzz: workflow_plan" {
    try testing.fuzz({}, struct {
        fn one(_: void, smith: *testing.Smith) !void {
            var buf: [16384]u8 = undefined;
            const bytes = buf[0..smith.slice(&buf)];
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            var problem: plan_file.Problem = .{};
            // M4b-2 R19: the one-task reading too.
            if (plan_file.parseWhole(a, bytes, "plan", &problem)) |whole| {
                try testing.expect(whole.tasks.len >= 1 and whole.tasks.len <= plan_file.max_tasks);
                for (whole.tasks) |t| try testing.expect(t.title.len + t.body.len <= plan_file.max_task_bytes);
            } else |e| if (e == error.OutOfMemory) return e;
            const plan = plan_file.parse(a, bytes, &problem) catch |e| switch (e) {
                error.OutOfMemory => return e,
                else => return,
            };
            try testing.expect(plan.tasks.len >= 1 and plan.tasks.len <= plan_file.max_tasks);
            for (plan.tasks, 0..) |t, i| {
                for (plan.tasks[0..i]) |u| try testing.expect(u.number != t.number);
                try testing.expect(t.title.len + t.body.len <= plan_file.max_task_bytes);
                try testing.expect(std.mem.indexOfScalar(u8, t.title, '\n') == null);
                try testing.expectEqualStrings(std.mem.trim(u8, t.body, " \t\r\n"), t.body);
                const p = try plan_file.preview(a, t);
                for (p) |c| try testing.expect(c >= 0x20 and c != 0x7f);
            }
        }
    }.one, .{ .corpus = &(@import("fuzz_seed").slices(.{plan_seed}) ++ @import("fuzz_corpus").workflow_plan.*) });
}

const status = @import("status.zig");

const status_seed = "Done.\n{\"status\": \"DONE\", \"x\": {\"y\": \"} {\"}}\n{\"approved\": false, \"findings\": [\"a\", \"\\u00e9\"]}\n{{{\"status\":";

test "fuzz: workflow_status" {
    try testing.fuzz({}, struct {
        fn one(_: void, smith: *testing.Smith) !void {
            var buf: [16384]u8 = undefined;
            const bytes = buf[0..smith.slice(&buf)];
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            _ = try status.readStatus(a, bytes);
            const v = try status.readVerdict(a, bytes);
            try testing.expect(v.findings.len <= status.max_findings);
            for (v.findings) |f| try testing.expect(f.len <= status.max_finding_bytes);
            if (v.note.len > 0) try testing.expect(!v.approved and v.findings.len == 0);
        }
    }.one, .{ .corpus = &(@import("fuzz_seed").slices(.{status_seed}) ++ @import("fuzz_corpus").workflow_status.*) });
}

const red_diff = @import("red_diff.zig");

const red_diff_seed = "diff --git a/t.zig b/t.zig\nnew file mode 100644\nindex 0000000..1111111\n--- /dev/null\n+++ b/t.zig\n@@ -0,0 +1,3 @@\n+test \"x\" {\n+    try f();\n+}\n" ++
    "diff --git \"a/q\\tx\" \"b/q\\tx\"\n--- \"a/q\\tx\"\n+++ \"b/q\\303\\251\\tx\"\n@@ -1 +1,2 @@\n--- old\n+++ new\n+ \n\\ No newline at end of file\n@@ -9,999999999999 +1 @@\nBinary files a/x and b/x differ\n";

fn blank(lines: []const []const u8) bool {
    for (lines) |l| for (l) |ch| if (ch != ' ' and ch != '\t') return false;
    return true;
}

test "fuzz: workflow_red_diff" {
    try testing.fuzz({}, struct {
        fn one(_: void, smith: *testing.Smith) !void {
            var buf: [16384]u8 = undefined;
            const bytes = buf[0..smith.slice(&buf)];
            var arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            const got = red_diff.blocks(a, bytes) catch |e| switch (e) {
                error.OutOfMemory => return e,
                error.TooManyBlocks => return,
            };
            try testing.expect(got.len <= red_diff.max_blocks);
            for (got) |b| {
                try testing.expect(b.path.len > 0 and b.lines.len > 0);
                try testing.expect(!blank(b.lines));
                for (b.lines) |l| try testing.expect(std.mem.indexOfScalar(u8, l, '\n') == null);
            }
            if (try red_diff.decodePath(a, bytes)) |p| try testing.expect(p.len > 0);
        }
    }.one, .{ .corpus = &(@import("fuzz_seed").slices(.{red_diff_seed}) ++ @import("fuzz_corpus").workflow_red_diff.*) });
}
