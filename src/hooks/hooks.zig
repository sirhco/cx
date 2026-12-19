//! Hooks front door (M2c): the user's commands at fixed points of a session, in Claude Code's
//! format. Depends on `shared` and `config` only. `names` maps tool names and arguments,
//! `payload` builds what a hook reads on stdin, `verdict` reads what it answers and combines
//! several answers, `fingerprint` is what a project's trust is stored for.
const std = @import("std");
const config = @import("../config/config.zig");
pub const names = @import("names.zig");
pub const payload = @import("payload.zig");
pub const verdict = @import("verdict.zig");
pub const fingerprint = @import("fingerprint.zig").fingerprint;
pub const Hook = config.Hook;
pub const Event = config.HookEvent;

pub const run = @import("run.zig");
pub const Ctx = run.Ctx;
pub const Selected = run.Selected;
pub const fire = run.fire;
pub const max_parallel = run.max_parallel;
pub const trust = @import("trust.zig");

/// The loaded lists and whether the project's run (R8). One per process (`runtime.Runtime`);
/// the UI changes `runs_project` while a turn may read it, so that goes through `mutex`.
pub const Hooks = struct {
    user: []const Hook = &.{},
    project: []const Hook = &.{},
    /// The project's MCP servers after M3a R2/R3, disabled ones included: trust covers them too.
    servers: []const config.McpServer = &.{},
    /// The lines of the project's listed language servers (M4a R6): trust covers them too.
    lsp_lines: []const []const u8 = &.{},
    /// R5 (M3a R6, M4a R7): of `project`, the enabled `servers` and `lsp_lines`.
    print: [64]u8 = @splat('0'),
    mutex: std.Io.Mutex = .init,
    /// Under `mutex`.
    runs_project: bool = false,

    pub fn init(user: []const Hook, project: []const Hook, servers: []const config.McpServer, lsp_lines: []const []const u8, runs_project: bool) Hooks {
        return .{ .user = user, .project = project, .servers = servers, .lsp_lines = lsp_lines, .print = fingerprint(project, servers, lsp_lines), .runs_project = runs_project };
    }

    /// The project has something to trust: hooks, enabled MCP servers (M3a R7) or listed
    /// language servers (M4a R7).
    pub fn hasProject(h: *const Hooks) bool {
        return h.project.len > 0 or h.projectServers() > 0 or h.lsp_lines.len > 0;
    }

    pub fn projectLanguageServers(h: *const Hooks) usize {
        return h.lsp_lines.len;
    }

    pub fn projectServers(h: *const Hooks) usize {
        return config.mcp_rules.enabledCount(h.servers);
    }

    pub fn projectRuns(h: *Hooks, io: std.Io) bool {
        h.mutex.lockUncancelable(io);
        defer h.mutex.unlock(io);
        return h.runs_project;
    }

    /// A changed answer counts from the next firing (R9).
    pub fn setProjectRuns(h: *Hooks, io: std.Io, on: bool) void {
        h.mutex.lockUncancelable(io);
        defer h.mutex.unlock(io);
        h.runs_project = on;
    }

    /// The user's hooks of `event`, then the project's when they run.
    pub fn select(h: *Hooks, io: std.Io, a: std.mem.Allocator, event: Event) error{OutOfMemory}![]const Selected {
        var out: std.ArrayList(Selected) = .empty;
        const with_project = h.projectRuns(io);
        for (h.user) |x| if (x.event == event) try out.append(a, .{ .hook = x, .project = false });
        if (with_project) {
            for (h.project) |x| if (x.event == event) try out.append(a, .{ .hook = x, .project = true });
        }
        return out.items;
    }
};

/// Why a session starts, for SessionStart's `source` (R16).
pub const Source = enum { startup, @"resume", clear };

/// Per conversation (`runtime.Conversation.hook_session`).
pub const Session = struct {
    /// SessionStart fired for this session.
    started: bool = false,
    source: Source = .startup,
    /// Wrapped SessionStart context not yet attached to a stored user message; in the
    /// conversation's arena.
    pending_context: []const u8 = "",
    said_updated_input: bool = false,
};

test {
    std.testing.refAllDecls(@This());
    _ = @import("names.zig");
    _ = @import("payload.zig");
    _ = @import("verdict.zig");
    _ = @import("fingerprint.zig");
    _ = @import("run.zig");
    _ = @import("trust.zig");
}

test "R8: the user's hooks always run, the project's only when they are trusted; SubagentStop too (M3b R26)" {
    const user_list = [_]Hook{
        .{ .event = .Stop, .command = "u1", .source = "u" },
        .{ .event = .PreToolUse, .command = "u2", .source = "u" },
        .{ .event = .SubagentStop, .command = "u3", .source = "u" },
    };
    const project_list = [_]Hook{
        .{ .event = .Stop, .command = "p1", .source = "p" },
        .{ .event = .SubagentStop, .command = "p2", .source = "p" },
    };
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var h = Hooks.init(&user_list, &project_list, &.{}, &.{}, false);
    try std.testing.expectEqualSlices(u8, &fingerprint(&project_list, &.{}, &.{}), &h.print);
    try std.testing.expect(!h.projectRuns(io));
    const before = try h.select(io, a, .Stop);
    try std.testing.expectEqual(@as(usize, 1), before.len);
    try std.testing.expectEqualStrings("u1", before[0].hook.command);
    try std.testing.expect(!before[0].project);
    h.setProjectRuns(io, true);
    try std.testing.expect(h.projectRuns(io));
    const after = try h.select(io, a, .Stop);
    try std.testing.expectEqual(@as(usize, 2), after.len);
    try std.testing.expectEqualStrings("u1", after[0].hook.command);
    try std.testing.expectEqualStrings("p1", after[1].hook.command);
    try std.testing.expect(after[1].project);
    const sub = try h.select(io, a, .SubagentStop);
    try std.testing.expectEqual(@as(usize, 2), sub.len);
    try std.testing.expectEqualStrings("u3", sub[0].hook.command);
    try std.testing.expectEqualStrings("p2", sub[1].hook.command);
    try std.testing.expectEqual(@as(usize, 0), (try h.select(io, a, .Notification)).len);
    // A changed answer counts from the next firing.
    h.setProjectRuns(io, false);
    try std.testing.expectEqual(@as(usize, 1), (try h.select(io, a, .Stop)).len);
}

test "a conversation's hook state starts with a new session" {
    const s: Session = .{};
    try std.testing.expect(!s.started and s.source == .startup and s.pending_context.len == 0 and !s.said_updated_input);
}

test "M3a R7: a project with only disabled servers and no hooks has nothing to trust" {
    const off = [_]config.McpServer{.{ .name = "a", .kind = .{ .local = .{ .command = &.{"x"} } }, .enabled = false, .source = "p", .project = true }};
    const on = [_]config.McpServer{.{ .name = "a", .kind = .{ .local = .{ .command = &.{"x"} } }, .source = "p", .project = true }};
    try std.testing.expect(!Hooks.init(&.{}, &.{}, &off, &.{}, false).hasProject());
    try std.testing.expect(Hooks.init(&.{}, &.{}, &on, &.{}, false).hasProject());
    try std.testing.expectEqual(@as(usize, 0), Hooks.init(&.{}, &.{}, &off, &.{}, false).projectServers());
    try std.testing.expectEqual(@as(usize, 1), Hooks.init(&.{}, &.{}, &on, &.{}, false).projectServers());
}

test "M4a R7: a project with only language servers has something to trust; lines change the print" {
    const lines = [_][]const u8{"LSP zls: /usr/bin/zls"};
    const h = Hooks.init(&.{}, &.{}, &.{}, &lines, false);
    try std.testing.expect(h.hasProject());
    try std.testing.expectEqual(@as(usize, 1), h.projectLanguageServers());
    try std.testing.expectEqualSlices(u8, &fingerprint(&.{}, &.{}, &lines), &h.print);
    try std.testing.expect(!Hooks.init(&.{}, &.{}, &.{}, &.{}, false).hasProject());
    try std.testing.expectEqual(@as(usize, 0), Hooks.init(&.{}, &.{}, &.{}, &.{}, false).projectLanguageServers());
}
