//! Workflows (M4b-1): `cx workflow plan|sdd <plan.md>` carries out a markdown plan task by task
//! on a branch and worktree of its own. Agent turns do the work; cx checks, commits, reviews
//! (`sdd`) and merges (`sdd`). `cli` calls `run`; nothing else imports this module.
const std = @import("std");
const vcs = @import("../vcs/vcs.zig");
pub const plan_file = @import("plan_file.zig");
pub const status = @import("status.zig");
pub const check = @import("check.zig");
pub const prompts = @import("prompts.zig");
pub const report = @import("report.zig");
pub const steps = @import("steps.zig");
pub const Task = plan_file.Task;
pub const Plan = plan_file.Plan;
pub const Status = report.Status;

pub const Engine = enum { plan, sdd };

/// R6: so that `wf-<stem>-t64` fits in a worktree name's 40 bytes.
pub const max_stem_bytes = 33;

/// R6: the plan file's name without `.md`, made safe by `vcs.names`, cut to 33 bytes and
/// stripped of a trailing `-`. In `buf`, or static.
pub fn stemOf(buf: *[vcs.names.max_len]u8, file: []const u8) []const u8 {
    const base = std.fs.path.basename(file);
    const bare = if (std.mem.endsWith(u8, base, ".md")) base[0 .. base.len - ".md".len] else base;
    const safe = vcs.names.sanitize(buf, bare);
    var n = @min(safe.len, max_stem_bytes);
    while (n > 0 and safe[n - 1] == '-') n -= 1;
    return safe[0..n];
}

/// R6, R16: `wf-<stem>`, or `wf-<stem>-t<position>` for a task's tree (1-based).
pub fn treeName(a: std.mem.Allocator, stem: []const u8, position: ?usize) error{OutOfMemory}![]const u8 {
    return if (position) |p| std.fmt.allocPrint(a, "wf-{s}-t{d}", .{ stem, p }) else std.fmt.allocPrint(a, "wf-{s}", .{stem});
}

test "M4b-1 R6: the stem is the safe file name without .md, at most 33 bytes, with no trailing -" {
    var buf: [vcs.names.max_len]u8 = undefined;
    try std.testing.expectEqualStrings("2026-12-19-cx-m4b1-workflows", stemOf(&buf, "docs/plans/2026-12-19-cx-m4b1-workflows.md"));
    try std.testing.expectEqualStrings("my-plan", stemOf(&buf, "/x/My Plan!.md"));
    try std.testing.expectEqualStrings("notes-txt", stemOf(&buf, "notes.txt"));
    try std.testing.expectEqualStrings("task", stemOf(&buf, "!!!.md"));
    const long = stemOf(&buf, "abcdefghij-abcdefghij-abcdefghij-xyz.md");
    try std.testing.expectEqualStrings("abcdefghij-abcdefghij-abcdefghij", long);
    const cut = stemOf(&buf, "A very long plan name that goes on and on.md");
    try std.testing.expectEqual(@as(usize, 33), cut.len);
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const most = try treeName(arena.allocator(), cut, 64);
    try std.testing.expect(most.len <= vcs.names.max_len);
    try std.testing.expect(vcs.names.valid(most));
    try std.testing.expectEqualStrings("wf-plan", try treeName(arena.allocator(), "plan", null));
    try std.testing.expectEqualStrings("wf-plan-t3", try treeName(arena.allocator(), "plan", 3));
}

test {
    std.testing.refAllDecls(@This());
    _ = @import("plan_file.zig");
    _ = @import("status.zig");
    _ = @import("check.zig");
    _ = @import("prompts.zig");
    _ = @import("report.zig");
    _ = @import("fuzz.zig");
    _ = @import("steps.zig");
    _ = @import("test_rig.zig");
    _ = @import("steps_test.zig");
}
