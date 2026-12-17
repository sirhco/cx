//! The text of `cx agent list` (M3b R11).
const std = @import("std");
const defs = @import("defs.zig");
const discover = @import("discover.zig");

/// R11: of a description.
pub const max_description_chars = 60;

/// A line per agent in source order: name, mode, source, description; then a `skipped` line
/// per skip and a `note:` line per note.
pub fn text(a: std.mem.Allocator, set: *const discover.Set) error{OutOfMemory}![]const u8 {
    const rows = try a.alloc([4][]const u8, set.agents.len);
    var widths: [3]usize = @splat(0);
    for (set.agents, rows) |x, *r| {
        r[0] = x.name;
        r[1] = if (x.hidden) try std.fmt.allocPrint(a, "{t} hidden", .{x.mode}) else @tagName(x.mode);
        r[2] = if (x.overrides) |o| try std.fmt.allocPrint(a, "{s} (overrides {s})", .{ x.source, o }) else x.source;
        r[3] = prefix(x.description, max_description_chars);
        for (0..3) |i| widths[i] = @max(widths[i], chars(r[i]));
    }
    var out: std.ArrayList(u8) = .empty;
    for (rows) |r| {
        const start = out.items.len;
        for (0..3) |i| {
            try out.appendSlice(a, r[i]);
            try out.appendNTimes(a, ' ', widths[i] - chars(r[i]) + 2);
        }
        try out.appendSlice(a, r[3]);
        out.items.len = start + std.mem.trimEnd(u8, out.items[start..], " ").len;
        try out.append(a, '\n');
    }
    for (set.skipped) |s| {
        if (s.name.len > 0)
            try out.print(a, "skipped {s}: agent {s}: {s}\n", .{ s.source, s.name, s.reason })
        else
            try out.print(a, "skipped {s}: {s}\n", .{ s.source, s.reason });
    }
    for (set.notes) |n| try out.print(a, "note: {s}\n", .{n});
    return out.items;
}

fn chars(s: []const u8) usize {
    return std.unicode.utf8CountCodepoints(s) catch s.len;
}

/// The first `max` characters of `s`.
fn prefix(s: []const u8, max: usize) []const u8 {
    var i: usize = 0;
    var n: usize = 0;
    while (i < s.len and n < max) : (n += 1) i += std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
    return s[0..@min(i, s.len)];
}

test "M3b R11: one line per agent, padded; then skipped and note lines" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const set: discover.Set = .{
        .arena = .init(std.testing.allocator),
        .agents = &.{
            .{ .name = "build", .mode = .primary, .description = "Builds" },
            .{ .name = "plan", .mode = .primary, .description = "Plans", .source = "~/.cx/config.jsonc", .overrides = "built-in" },
            .{ .name = "title", .mode = .internal, .hidden = true, .description = "Writes titles" },
            .{ .name = "foo", .description = "dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd", .source = ".cx/agents/foo.md" },
        },
        .skipped = &.{
            .{ .source = ".cx/agents/plan.md", .name = "plan", .reason = "a project agent cannot replace one that exists" },
            .{ .source = "~/.cx/config.jsonc", .reason = "agent must be an object of agent names" },
        },
        .notes = &.{"agent bar in .claude/agents/bar.md: NotebookEdit has no cx tool; dropped"},
    };
    try std.testing.expectEqualStrings(
        \\build  primary          built-in                                 Builds
        \\plan   primary          ~/.cx/config.jsonc (overrides built-in)  Plans
        \\title  internal hidden  built-in                                 Writes titles
        \\foo    subagent         .cx/agents/foo.md                        dddddddddddddddddddddddddddddddddddddddddddddddddddddddddddd
        \\skipped .cx/agents/plan.md: agent plan: a project agent cannot replace one that exists
        \\skipped ~/.cx/config.jsonc: agent must be an object of agent names
        \\note: agent bar in .claude/agents/bar.md: NotebookEdit has no cx tool; dropped
        \\
    , try text(a, &set));
}

test "M3b R2, R11: the built-ins as listed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var set = discover.Set.builtinsOnly(std.testing.allocator);
    defer set.deinit();
    const out = try text(arena.allocator(), &set);
    var lines = std.mem.splitScalar(u8, std.mem.trimEnd(u8, out, "\n"), '\n');
    var n: usize = 0;
    while (lines.next()) |l| : (n += 1) {
        var words = std.mem.tokenizeScalar(u8, l, ' ');
        try std.testing.expectEqualStrings(defs.builtins[n].name, words.next().?);
        const mode = words.next().?;
        try std.testing.expectEqualStrings(@tagName(defs.builtins[n].mode), mode);
        if (defs.builtins[n].hidden) try std.testing.expectEqualStrings("hidden", words.next().?);
        try std.testing.expectEqualStrings("built-in", words.next().?);
    }
    try std.testing.expectEqual(@as(usize, 6), n);
}
