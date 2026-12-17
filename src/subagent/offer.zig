//! M3b R21: what a child is offered: what both its agent's and the parent agent's tool lists
//! allow, never `task`, and nothing that a rule without a pattern of either agent denies.
const std = @import("std");
const tools = @import("../tools/tools.zig");
const permissions = @import("../permissions/permissions.zig");
const defs = @import("defs.zig");

/// Points at both agents; must not move while a turn uses its `offered()`.
pub const Both = struct {
    parent: *const defs.Agent,
    child: *const defs.Agent,

    pub fn offered(b: *const Both) tools.Offered {
        return .{ .agent = b.child.name, .ctx = b, .allowsFn = allows };
    }
};

fn allows(ctx: *const anyopaque, name: []const u8) bool {
    const b: *const Both = @ptrCast(@alignCast(ctx));
    if (std.mem.eql(u8, name, "task")) return false;
    return b.parent.tools.offers(name) and b.child.tools.offers(name) and !closed(b.parent.rules, name) and !closed(b.child.rules, name);
}

/// A deny without a pattern in `rules` closes the tool `name` (R21's table).
pub fn closed(rules: []const permissions.Rule, name: []const u8) bool {
    for (rules) |r| if (r.action == .deny and r.pattern == null and covers(r.tool, name)) return true;
    return false;
}

fn covers(tool: permissions.RuleTool, name: []const u8) bool {
    return switch (tool) {
        .edit => oneOf(name, &.{ "write", "edit", "apply_patch" }),
        .shell => std.mem.eql(u8, name, "shell"),
        .web => oneOf(name, &.{ "web_fetch", "web_search" }),
        .read => oneOf(name, &.{ "read", "glob", "grep" }),
        .mcp => std.mem.startsWith(u8, name, "mcp__") or std.mem.eql(u8, name, "toolbox"),
        .any => covers(.edit, name) or covers(.shell, name) or covers(.web, name) or covers(.read, name) or covers(.mcp, name),
    };
}

fn oneOf(name: []const u8, list: []const []const u8) bool {
    for (list) |n| if (std.mem.eql(u8, n, name)) return true;
    return false;
}

const T = std.testing;

fn names(b: *const Both, list: []const []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    const o = b.offered();
    for (list) |n| if (o.allows(n)) {
        if (out.items.len > 0) try out.append(T.allocator, ' ');
        try out.appendSlice(T.allocator, n);
    };
    return out.toOwnedSlice(T.allocator);
}

const all_tools = [_][]const u8{ "read", "write", "edit", "apply_patch", "glob", "grep", "shell", "web_fetch", "web_search", "todo", "question", "read_tool_result", "skill", "task", "mcp__gh__issues" };

fn expectOffered(parent: *const defs.Agent, child: *const defs.Agent, want: []const u8) !void {
    const b: Both = .{ .parent = parent, .child = child };
    const got = try names(&b, &all_tools);
    defer T.allocator.free(got);
    try T.expectEqualStrings(want, got);
}

test "M3b R21: a child is offered what both agents allow, never task, never what a pattern-less deny closes" {
    const build = &defs.builtins[0];
    const plan = &defs.builtins[1];
    const explore = &defs.builtins[2];
    const general = &defs.builtins[3];
    try expectOffered(build, general, "read write edit apply_patch glob grep shell web_fetch web_search todo question read_tool_result skill mcp__gh__issues");
    try expectOffered(build, explore, "read glob grep read_tool_result");
    // `plan` allows no writes and denies edit, shell and mcp: its child of `general` gets none of them.
    try expectOffered(plan, general, "read glob grep web_fetch web_search todo question read_tool_result skill");
    try expectOffered(plan, explore, "read glob grep read_tool_result");
    const no_web: defs.Agent = .{ .name = "noweb", .rules = &.{.{ .tool = .web, .action = .deny }} };
    try expectOffered(build, &no_web, "read write edit apply_patch glob grep shell todo question read_tool_result skill mcp__gh__issues");
    // A deny with a pattern closes nothing here: the decision handles it call by call.
    const some_shell: defs.Agent = .{ .name = "some", .rules = &.{.{ .tool = .shell, .pattern = "rm *", .action = .deny }} };
    try expectOffered(build, &some_shell, "read write edit apply_patch glob grep shell web_fetch web_search todo question read_tool_result skill mcp__gh__issues");
    const nothing: defs.Agent = .{ .name = "nothing", .rules = &.{.{ .tool = .any, .action = .deny }} };
    try expectOffered(build, &nothing, "todo question read_tool_result skill");
    const reads: defs.Agent = .{ .name = "noread", .rules = &.{.{ .tool = .read, .action = .deny }} };
    try expectOffered(&reads, general, "write edit apply_patch shell web_fetch web_search todo question read_tool_result skill mcp__gh__issues");
}

test "M3b R21: the offer names the child's agent" {
    const b: Both = .{ .parent = &defs.builtins[0], .child = &defs.builtins[2] };
    try T.expectEqualStrings("explore", b.offered().agent);
}
