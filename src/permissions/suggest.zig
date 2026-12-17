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
    // A hook that asks is asked again at every call: nothing to remember (M2c R18).
    // Nor an agent's rule, which approvals never satisfy (M3b R7).
    if (v.decision != .ask or v.why == .danger or v.why == .unverified or v.why == .hook or v.why == .agent_rule) return .{};
    const a = candidate(p, targets[v.target]) orelse return .{};
    var with = p;
    with.session_approvals = try std.mem.concat(arena, Approval, &.{ p.session_approvals, &.{a} });
    if (decide_mod.decide(with, targets).decision != .allow) return .{};
    return .{ .session = a, .project = if (a == .edits) null else a };
}

fn candidate(p: decide_mod.Policy, t: Target) ?Approval {
    switch (t.subject) {
        .other => return null,
        .mcp => |name| return .{ .tool = name },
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

/// Every site of a call is. One in the file can have been changed by hand.
fn isSite(s: []const u8) bool {
    for (s) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.indexOfScalar(u8, ".-_:[]", c) == null) return false;
    return s.len > 0;
}

/// An offered name (M3a R5). One in the file can have been changed by hand.
fn isToolName(s: []const u8) bool {
    for (s) |c| if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '-') return false;
    return s.len > 0;
}

/// What will be allowed, in one line. Words, folders and sites are quoted so that the line can be
/// read in one way only. So is the first word of a command when the text of another approval
/// starts with it. What a terminal would not show is in it as it is.
pub fn text(arena: std.mem.Allocator, a: Approval) std.mem.Allocator.Error![]const u8 {
    switch (a) {
        .edits => return "all edits in this project",
        .site => |s| return std.fmt.allocPrint(arena, "web pages of {s}", .{if (isSite(s)) s else try lex.quoteWord(arena, s)}),
        .folder => |f| return std.fmt.allocPrint(arena, "{s} everything in {s}", .{ if (f.edit) "edit" else "read", try lex.quoteWord(arena, f.path) }),
        .tool => |n| return std.fmt.allocPrint(arena, "the MCP tool {s}", .{if (isToolName(n)) n else try lex.quoteWord(arena, n)}),
        .command => |c| {
            var out: std.ArrayList(u8) = .empty;
            for (c.words, 0..) |w, i| {
                if (i > 0) try out.append(arena, ' ');
                const ours = i == 0 and for ([_][]const u8{ "all", "web", "read", "edit", "the" }) |x| {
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

test "R14, R20: no name of a folder or word of a command changes what the line says" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]struct { Approval, []const u8 }{
        .{ .{ .command = .{ .words = &.{"touch"}, .start = true } }, "touch …" },
        .{ .{ .command = .{ .words = &.{ "touch", "…" }, .start = false } }, "touch '…'" },
        .{ .{ .command = .{ .words = &.{ "touch", "…" }, .start = true } }, "touch '…' …" },
        .{ .{ .command = .{ .words = &.{"touch …"}, .start = false } }, "'touch …'" },
        .{ .{ .folder = .{ .path = "/d/a_b-c.d", .edit = true } }, "edit everything in /d/a_b-c.d" },
        .{ .{ .folder = .{ .path = "/d e", .edit = false } }, "read everything in '/d e'" },
        .{ .{ .folder = .{ .path = "/d and everything in /e", .edit = false } }, "read everything in '/d and everything in /e'" },
        .{ .{ .folder = .{ .path = "/d …", .edit = true } }, "edit everything in '/d …'" },
        .{ .{ .folder = .{ .path = "/d'", .edit = true } }, "edit everything in '/d'\\'''" },
        .{ .{ .site = "a-b.com:8080" }, "web pages of a-b.com:8080" },
        .{ .{ .site = "[::1]:80" }, "web pages of [::1]:80" },
        .{ .{ .site = "a.com and b.com" }, "web pages of 'a.com and b.com'" },
    }) |c| try std.testing.expectEqualStrings(c[1], try text(a, c[0]));
}
