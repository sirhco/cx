//! What lives longer than a call: the mode, the rules and the approvals. The UI changes it
//! while a turn reads it, so every access takes the mutex, and a decision gets a copy.
const std = @import("std");
const decide_mod = @import("decide.zig");
const patterns = @import("patterns.zig");
const store_mod = @import("store.zig");
const types = @import("types.zig");
const Approval = types.Approval;

/// Most approvals of a session.
pub const max_session = 1000;

pub const Scope = enum { session, project };

pub const State = struct {
    gpa: std.mem.Allocator,
    io: std.Io,
    /// Borrowed, like the places. They do not change.
    user_rules: []const types.Rule,
    project_rules: []const types.Rule,
    places: patterns.Places,
    store: store_mod.Store,
    /// Held from reading the project's file to having its list in `project`, so that the last
    /// list is the one of the file. It waits for the disk: only `load` and `change` take it,
    /// before `mutex`.
    changing: std.Io.Mutex = .init,
    mutex: std.Io.Mutex = .init,
    // Under `mutex`:
    mode: types.Mode,
    session: std.ArrayList(Approval) = .empty,
    session_arena: std.heap.ArenaAllocator,
    project: []const Approval = &.{},
    project_arena: std.heap.ArenaAllocator,

    pub const Options = struct {
        mode: types.Mode = .ask,
        user_rules: []const types.Rule = &.{},
        project_rules: []const types.Rule = &.{},
        places: patterns.Places,
        /// CX_HOME.
        home: []const u8,
    };

    pub fn init(gpa: std.mem.Allocator, io: std.Io, o: Options) State {
        return .{
            .gpa = gpa,
            .io = io,
            .user_rules = o.user_rules,
            .project_rules = o.project_rules,
            .places = o.places,
            .store = .{ .io = io, .home = o.home, .root = o.places.real_root },
            .mode = o.mode,
            .session_arena = .init(gpa),
            .project_arena = .init(gpa),
        };
    }

    pub fn deinit(s: *State) void {
        s.session_arena.deinit();
        s.project_arena.deinit();
        s.* = undefined;
    }

    /// Reads the project's approvals. On an error there are none.
    pub fn load(s: *State) !void {
        try s.changing.lock(s.io);
        defer s.changing.unlock(s.io);
        var arena = std.heap.ArenaAllocator.init(s.gpa);
        errdefer arena.deinit();
        const list = try s.store.load(arena.allocator());
        s.setProject(arena, list);
    }

    /// `arena` as it is after `list` was made in it.
    fn setProject(s: *State, arena: std.heap.ArenaAllocator, list: []const Approval) void {
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        s.project_arena.deinit();
        s.project_arena = arena;
        s.project = list;
    }

    pub fn getMode(s: *State) types.Mode {
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        return s.mode;
    }

    pub fn setMode(s: *State, mode: types.Mode) void {
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        s.mode = mode;
    }

    /// For one decision. The lists are copied to `arena`; rules are borrowed.
    pub fn policy(s: *State, arena: std.mem.Allocator) std.mem.Allocator.Error!decide_mod.Policy {
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        return .{
            .mode = s.mode,
            .user_rules = s.user_rules,
            .project_rules = s.project_rules,
            .places = s.places,
            .session_approvals = try copy(arena, s.session.items),
            .project_approvals = try copy(arena, s.project),
        };
    }

    fn copy(arena: std.mem.Allocator, list: []const Approval) std.mem.Allocator.Error![]const Approval {
        const out = try arena.alloc(Approval, list.len);
        for (list, out) |x, *to| to.* = try x.dupe(arena);
        return out;
    }

    pub fn remember(s: *State, scope: Scope, a: Approval) !void {
        if (scope == .project) return s.change(.{ .add = a });
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        for (s.session.items) |x| if (x.eql(a)) return;
        if (s.session.items.len >= max_session) return error.TooManyApprovals;
        const own = s.session_arena.allocator();
        try s.session.append(own, try a.dupe(own));
    }

    pub fn forget(s: *State, scope: Scope, a: Approval) !void {
        if (scope == .project) return s.change(.{ .remove = a });
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        for (s.session.items, 0..) |x, i| if (x.eql(a)) {
            _ = s.session.orderedRemove(i);
            return;
        };
    }

    fn change(s: *State, c: store_mod.Change) !void {
        try s.changing.lock(s.io);
        defer s.changing.unlock(s.io);
        var arena = std.heap.ArenaAllocator.init(s.gpa);
        errdefer arena.deinit();
        const list = try s.store.change(arena.allocator(), c);
        s.setProject(arena, list);
    }

    /// `/clear` and `/resume`.
    pub fn endSession(s: *State) void {
        s.mutex.lockUncancelable(s.io);
        defer s.mutex.unlock(s.io);
        s.session = .empty;
        _ = s.session_arena.reset(.free_all);
    }
};

test "R18, R24: the state of a session" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(home);
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const o: State.Options = .{ .home = home, .places = .{ .root = "/p", .real_root = "/p", .home = null } };
    const site: Approval = .{ .site = "a.com" };
    {
        var s: State = .init(gpa, io, o);
        defer s.deinit();
        try s.load();
        try s.remember(.session, site);
        try s.remember(.session, site);
        try s.remember(.session, .edits);
        try s.remember(.project, site);
        try s.remember(.project, .{ .command = .{ .words = &.{ "zig", "build" }, .start = true } });
        try std.testing.expectError(error.OnlyForSession, s.remember(.project, .edits));
        const before = try s.policy(a);
        try std.testing.expectEqual(@as(usize, 2), before.session_approvals.len);
        try std.testing.expectEqual(@as(usize, 2), before.project_approvals.len);
        s.setMode(.auto);
        try s.forget(.session, site);
        s.endSession();
        const after = try s.policy(a);
        try std.testing.expectEqual(@as(usize, 0), after.session_approvals.len);
        try std.testing.expectEqual(@as(usize, 2), after.project_approvals.len);
        try std.testing.expect(after.mode == .auto and before.mode == .ask);
        try std.testing.expectEqualStrings("a.com", before.session_approvals[0].site); // a copy
    }
    var s: State = .init(gpa, io, o);
    defer s.deinit();
    try s.load();
    try s.forget(.project, site);
    const p = try s.policy(a);
    try std.testing.expectEqual(@as(usize, 1), p.project_approvals.len);
    try std.testing.expect(p.project_approvals[0].command.start);
    for (0..max_session) |i| try s.remember(.session, .{ .site = try std.fmt.allocPrint(a, "{d}", .{i}) });
    try std.testing.expectError(error.TooManyApprovals, s.remember(.session, site));
}

test "R18: a remembered approval does not depend on the memory of the call" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(home);
    var s: State = .init(gpa, io, .{ .home = home, .places = .{ .root = "/p", .real_root = "/p", .home = null, .real_home = null } });
    defer s.deinit();
    for ([_]Scope{ .session, .project }) |scope| {
        var site = "a.com".*;
        try s.remember(scope, .{ .site = &site });
        @memset(&site, 'x');
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const p = try s.policy(arena.allocator());
        const list = if (scope == .session) p.session_approvals else p.project_approvals;
        try std.testing.expectEqualStrings("a.com", list[0].site);
    }
}

test "R18: a stored folder for edits that holds the project does not cover the project" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(home);
    try tmp.dir.writeFile(io, .{ .sub_path = store_mod.file_name, .data = "{\"projects\":{\"/w/p\":[{\"edit\":\"/w\"}]}}" });
    var s: State = .init(gpa, io, .{ .home = home, .places = .{ .root = "/w/p", .real_root = "/w/p", .home = null } });
    defer s.deinit();
    try s.load();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const p = try s.policy(arena.allocator());
    for ([_]struct { []const u8, bool, bool, types.Decision }{
        .{ "/w/p/f", true, false, .ask },
        .{ "/w/p/.git/config", true, true, .ask },
        .{ "/w/other/f", false, false, .allow },
    }) |c| {
        const t: types.Target = .{ .subject = .{ .edit = .{ .given = c[0], .real = c[0], .inside = c[1], .guarded = c[2] } }, .text = "" };
        try std.testing.expectEqual(c[3], decide_mod.decide(p, &.{t}).decision);
    }
}

test "R18: without valid UTF-8 an approval is only for the session" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(std.testing.io, ".", gpa);
    defer gpa.free(home);
    for ([_]struct { []const u8, Approval, anyerror }{
        .{ "/p\xff", .{ .site = "a.com" }, error.UnusableRoot },
        .{ "/p", .{ .command = .{ .words = &.{ "x", "\xff" }, .start = false } }, error.UnusableApproval },
    }) |c| {
        var s: State = .init(gpa, std.testing.io, .{ .home = home, .places = .{ .root = c[0], .real_root = c[0], .home = null } });
        defer s.deinit();
        try s.load();
        try std.testing.expectError(c[2], s.remember(.project, c[1]));
        try s.remember(.session, c[1]);
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const p = try s.policy(arena.allocator());
        try std.testing.expectEqual(@as(usize, 0), p.project_approvals.len);
        try std.testing.expect(p.session_approvals[0].eql(c[1]));
    }
}

test "R18, R20: changes at the same time end with what the file has" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const home = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(home);
    var s: State = .init(gpa, io, .{ .home = home, .places = .{ .root = "/p", .real_root = "/p", .home = null } });
    defer s.deinit();
    const S = struct {
        fn go(state: *State, n: usize, failed: *std.atomic.Value(bool)) void {
            work(state, n) catch failed.store(true, .release);
        }
        fn work(state: *State, n: usize) !void {
            const sites = [_][]const u8{ "a", "b", "c", "d" };
            for (0..3) |i| {
                try state.remember(.project, .{ .site = sites[n] });
                try state.forget(.project, .{ .site = sites[(n + i) % sites.len] });
            }
        }
    };
    for (0..40) |_| {
        var failed: std.atomic.Value(bool) = .init(false);
        {
            var threads: [4]std.Thread = undefined;
            var started: usize = 0;
            defer for (threads[0..started]) |x| x.join();
            for (&threads, 0..) |*x, n| {
                x.* = try std.Thread.spawn(.{}, S.go, .{ &s, n, &failed });
                started += 1;
            }
        }
        try std.testing.expect(!failed.load(.acquire));
        var arena = std.heap.ArenaAllocator.init(gpa);
        defer arena.deinit();
        const in_file = try s.store.load(arena.allocator());
        try std.testing.expectEqualDeep(in_file, (try s.policy(arena.allocator())).project_approvals);
    }
}
