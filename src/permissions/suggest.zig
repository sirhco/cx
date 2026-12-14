//! What the prompt's "this session" and "this project" would remember.
const std = @import("std");
const command = @import("command.zig");
const decide_mod = @import("decide.zig");
const lex = @import("command_lex.zig");
const patterns = @import("patterns.zig");
const types = @import("types.zig");
const Approval = types.Approval;
const Target = types.Target;

pub const Offers = struct {
    session: ?Approval = null,
    project: ?Approval = null,
};

/// Only what would let the whole call run by itself.
pub fn offers(arena: std.mem.Allocator, p: decide_mod.Policy, targets: []const Target, v: decide_mod.Verdict) std.mem.Allocator.Error!Offers {
    if (v.decision != .ask or v.why == .danger or v.why == .unverified) return .{};
    const a = candidate(p, targets[v.target]) orelse return .{};
    var with = p;
    with.session_approvals = try std.mem.concat(arena, Approval, &.{ p.session_approvals, &.{a} });
    if (decide_mod.decide(with, targets).decision != .allow) return .{};
    return .{ .session = a, .project = if (a == .edits) null else a };
}

fn candidate(p: decide_mod.Policy, t: Target) ?Approval {
    switch (t.subject) {
        .other => return null,
        .web => |s| return if (s.len > 0) .{ .site = s } else null,
        .command => |c| {
            const words = c.plain orelse return null;
            const f: patterns.Form = if (c.walks) .{ .words = words.len } else patterns.form(words);
            return .{ .command = .{ .words = words[0..f.words], .start = f.start } };
        },
        .read, .edit => |x| {
            // Nor can it be told what the folder is above.
            if (p.places.home_unknown or p.places.root_unknown) return null;
            const edit = t.subject == .edit;
            if (x.inside) return if (edit) .edits else null;
            const folder = if (x.folder) x.real else std.fs.path.dirnamePosix(x.real) orelse return null;
            if (std.mem.eql(u8, folder, "/")) return null;
            // Not the home folder or one above it.
            for ([_]?[]const u8{ p.places.home, p.places.real_home }) |home| if (home) |h| if (patterns.below(h, folder) != null) return null;
            // Edits in the project have an approval of their own.
            if (edit) for ([_][]const u8{ p.places.root, p.places.real_root }) |root| if (patterns.below(root, folder) != null) return null;
            return .{ .folder = .{ .path = folder, .edit = edit } };
        },
    }
}

/// What will be allowed, in one line. Words are quoted so that the line can be read in one way
/// only. So is the first one of a command when the text of another approval starts with it.
pub fn text(arena: std.mem.Allocator, a: Approval) std.mem.Allocator.Error![]const u8 {
    switch (a) {
        .edits => return "all edits in this project",
        .site => |s| return std.fmt.allocPrint(arena, "web pages of {s}", .{s}),
        .folder => |f| return std.fmt.allocPrint(arena, "{s} everything in {s}", .{ if (f.edit) "edit" else "read", f.path }),
        .command => |c| {
            var out: std.ArrayList(u8) = .empty;
            for (c.words, 0..) |w, i| {
                if (i > 0) try out.append(arena, ' ');
                const ours = i == 0 and for ([_][]const u8{ "all", "web", "read", "edit" }) |x| {
                    if (std.mem.eql(u8, w, x)) break true;
                } else false;
                if (ours) try out.print(arena, "'{s}'", .{w}) else try out.appendSlice(arena, try lex.quoteWord(arena, w));
            }
            if (c.start) try out.appendSlice(arena, " …");
            return out.items;
        },
    }
}

test "R20: the text of a command is never that of another approval" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]struct { Approval, []const []const u8, []const u8 }{
        .{ .edits, &.{ "all", "edits", "in", "this", "project" }, "'all' edits in this project" },
        .{ .{ .site = "a.com" }, &.{ "web", "pages", "of", "a.com" }, "'web' pages of a.com" },
        .{ .{ .folder = .{ .path = "/d", .edit = false } }, &.{ "read", "everything", "in", "/d" }, "'read' everything in /d" },
        .{ .{ .folder = .{ .path = "/d", .edit = true } }, &.{ "edit", "everything", "in", "/d" }, "'edit' everything in /d" },
    }) |c| {
        const got = try text(a, .{ .command = .{ .words = c[1], .start = false } });
        try std.testing.expectEqualStrings(c[2], got);
        try std.testing.expect(!std.mem.eql(u8, got, try text(a, c[0])));
    }
    try std.testing.expectEqualStrings("zig read …", try text(a, .{ .command = .{ .words = &.{ "zig", "read" }, .start = true } }));
}
