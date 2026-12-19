//! The `workflow_plan` fuzz target (M4b-1 R27): any bytes through the plan parser and the
//! preview. `workflow_status`: any bytes through the status and verdict readers.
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
