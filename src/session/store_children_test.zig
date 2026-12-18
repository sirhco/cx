//! M3b R17, R18: child sessions in the store.
const std = @import("std");
const store_mod = @import("store.zig");
const Store = store_mod.Store;
const Meta = store_mod.Meta;

const gpa = std.testing.allocator;
const io = std.testing.io;

const Fixture = struct {
    tmp: std.testing.TmpDir,
    home: [:0]u8,
    store: Store,

    fn init() !Fixture {
        var tmp = std.testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const home = try tmp.dir.realPathFileAlloc(io, ".", gpa);
        return .{ .tmp = tmp, .home = home, .store = Store.init(gpa, io, home) };
    }

    fn deinit(f: *Fixture) void {
        gpa.free(f.home);
        f.tmp.cleanup();
    }

    /// A closed session's id, in `a`.
    fn parent(f: *Fixture, a: std.mem.Allocator, root: []const u8) ![]const u8 {
        const s = try f.store.create(root, "fake/m");
        defer s.close();
        return a.dupe(u8, s.id);
    }

    fn child(f: *Fixture, a: std.mem.Allocator, root: []const u8, of: []const u8, agent: []const u8) ![]const u8 {
        // Ids sort by their millisecond: one apart keeps the order these tests expect.
        try io.sleep(.fromMilliseconds(2), .awake);
        const s = try f.store.createChild(root, "fake/small", of, agent, "Find the code");
        defer s.close();
        return a.dupe(u8, s.id);
    }

    fn indexText(f: *Fixture) ![]u8 {
        return f.tmp.dir.readFileAlloc(io, "sessions/index.jsonl", gpa, .limited(1 << 20));
    }
};

test "M3b R17: a child's meta and index line; newest leaves children out" {
    var f = try Fixture.init();
    defer f.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const p = try f.parent(a, "/p");
    const c = try f.child(a, "/p", p, "explore");

    const m = (try f.store.childMeta(a, "/p", c)).?;
    try std.testing.expectEqualStrings(p, m.parent);
    try std.testing.expectEqualStrings("explore", m.agent);
    try std.testing.expectEqualStrings("Find the code", m.title);
    try std.testing.expectEqualStrings("fake/small", m.model);
    try std.testing.expectEqualStrings("", (try f.store.childMeta(a, "/p", p)).?.parent);
    try std.testing.expectEqual(null, try f.store.childMeta(a, "/p", "../../x"));
    try std.testing.expectEqual(null, try f.store.childMeta(a, "/q", c));

    const index = try f.indexText();
    defer gpa.free(index);
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, index, "\n"), '\n');
    const first = lines.next().?;
    try std.testing.expect(std.mem.indexOf(u8, first, "parent") == null and std.mem.indexOf(u8, first, "agent") == null);
    const second = lines.next().?;
    const want = try std.fmt.allocPrint(a, "\"parent\":\"{s}\",\"agent\":\"explore\"", .{p});
    try std.testing.expect(std.mem.indexOf(u8, second, want) != null);

    const newest = (try f.store.newest(gpa, "/p")).?;
    defer gpa.free(newest);
    try std.testing.expectEqualStrings(p, newest);
}

test "M3b R17: list drops children by the index, before its cap of metas" {
    var f = try Fixture.init();
    defer f.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const p = try f.parent(a, "/p");
    for (0..5) |_| _ = try f.child(a, "/p", p, "general");
    // The cap is lower than the children: without the index they would push the parent out.
    f.store.max_listed_metas = 3;
    const listed = try f.store.list(a, "/p", 10);
    try std.testing.expectEqual(@as(usize, 1), listed.len);
    try std.testing.expectEqualStrings(p, listed[0].id);
}

test "M3b R17: list also skips a child whose index line is gone" {
    var f = try Fixture.init();
    defer f.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const p = try f.parent(a, "/p");
    _ = try f.child(a, "/p", p, "general");
    try f.tmp.dir.deleteFile(io, "sessions/index.jsonl");
    const listed = try f.store.list(a, "/p", 10);
    try std.testing.expectEqual(@as(usize, 1), listed.len);
    try std.testing.expectEqualStrings(p, listed[0].id);
}

test "M3b R18, R35: children of a parent and agent, newest first, at most max" {
    var f = try Fixture.init();
    defer f.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const p = try f.parent(a, "/p");
    const other = try f.parent(a, "/p");
    var ids: [4][]const u8 = undefined;
    for (&ids) |*id| id.* = try f.child(a, "/p", p, "explore");
    _ = try f.child(a, "/p", p, "general");
    _ = try f.child(a, "/p", other, "explore");
    _ = try f.child(a, "/q", p, "explore");

    const got = try f.store.children(a, "/p", p, "explore", 3);
    try std.testing.expectEqual(@as(usize, 3), got.len);
    try std.testing.expectEqualStrings(ids[3], got[0]);
    try std.testing.expectEqualStrings(ids[2], got[1]);
    try std.testing.expectEqualStrings(ids[1], got[2]);
    try std.testing.expectEqual(@as(usize, 0), (try f.store.children(a, "/p", p, "plan", 20)).len);
    try std.testing.expectEqual(@as(usize, 0), (try f.store.children(a, "/p", ids[0], "explore", 20)).len);
}

test "M3b R32: a child's meta keeps its worktree" {
    var f = try Fixture.init();
    defer f.deinit();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const p = try f.parent(a, "/p");
    const s = try f.store.createChildIn("/p", "fake/small", .{ .parent = p, .agent = "general", .title = "Fix", .worktree = "fix", .worktree_path = "/p/.worktrees/fix", .worktree_id = "0123abcd" });
    const id = try a.dupe(u8, s.id);
    s.close();
    const m = (try f.store.childMeta(a, "/p", id)).?;
    try std.testing.expectEqualStrings("fix", m.worktree);
    try std.testing.expectEqualStrings("/p/.worktrees/fix", m.worktree_path);
    try std.testing.expectEqualStrings("0123abcd", m.worktree_id);
    try std.testing.expectEqualStrings(p, m.parent);
    try std.testing.expectEqualStrings("Fix", m.title);
    // A child without one has none.
    const c = try f.child(a, "/p", p, "explore");
    const plain = (try f.store.childMeta(a, "/p", c)).?;
    try std.testing.expectEqualStrings("", plain.worktree);
    try std.testing.expectEqualStrings("", plain.worktree_path);
    try std.testing.expectEqualStrings("", plain.worktree_id);
}
