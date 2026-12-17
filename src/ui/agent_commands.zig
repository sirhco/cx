//! `/agent` (M3b R9): the rows of its list.
const std = @import("std");
const shared = @import("../shared/shared.zig");
const subagent = @import("../subagent/subagent.zig");
const picker = @import("picker.zig");

pub const title = "Agent";

pub const Rows = struct { items: []const picker.Item, current: usize };

/// The agents that may be the primary one and are not hidden, in the set's order; `current`
/// is the row of the agent named so, or the first.
pub fn rows(a: std.mem.Allocator, set: *const subagent.Set, current: []const u8) error{OutOfMemory}!Rows {
    var out: std.ArrayList(picker.Item) = .empty;
    var at: usize = 0;
    for (set.agents) |x| {
        if (!x.usableAsPrimary() or x.hidden) continue;
        if (std.mem.eql(u8, x.name, current)) at = out.items.len;
        try out.append(a, .{ .label = x.name, .detail = try shared.sanitize.line(a, x.description) });
    }
    return .{ .items = out.items, .current = at };
}

test "M3b R9: the list has the primary agents that are not hidden, at the current one" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const set: subagent.Set = .{
        .arena = .init(std.testing.allocator),
        .agents = &.{
            subagent.defs.builtins[0],
            subagent.defs.builtins[1],
            subagent.defs.builtins[2],
            .{ .name = "rev", .mode = .all, .description = "Re\x1bviews" },
            .{ .name = "secret", .mode = .primary, .hidden = true },
            subagent.defs.builtins[5],
        },
    };
    const r = try rows(arena.allocator(), &set, "rev");
    try std.testing.expectEqual(@as(usize, 3), r.items.len);
    for (r.items, [_][]const u8{ "build", "plan", "rev" }) |it, n| try std.testing.expectEqualStrings(n, it.label);
    try std.testing.expectEqual(@as(usize, 2), r.current);
    try std.testing.expect(std.mem.indexOfScalar(u8, r.items[2].detail, 0x1b) == null);
    try std.testing.expectEqual(@as(usize, 0), (try rows(arena.allocator(), &set, "")).current);
}
