//! LA R2: the summaries of the built-in tools, through the registry as the agent loop calls them.
const std = @import("std");
const shared = @import("../shared/shared.zig");
const tool = @import("tool.zig");
const registry = @import("registry.zig");
const file_tools = @import("file_tools.zig");
const chat = shared.chat;

const T = std.testing;
const TestEnv = registry.TestEnv;
const Registry = registry.Registry;

/// Runs one call and checks its status and summary; a call without a summary has no change either.
fn expectShown(t: *TestEnv, reg: *const Registry, name: []const u8, args: []const u8, status: chat.ToolStatus, want: []const u8) !void {
    const e = reg.executeShown(&t.ctx, .{ .id = "1", .name = name, .args_json = args });
    errdefer std.debug.print("{s} {s}: {t} \"{s}\"\n{s}\n", .{ name, args, e.result.status, e.shown.summary, e.result.content });
    try T.expectEqual(status, e.result.status);
    try T.expectEqualStrings(want, e.shown.summary);
    if (want.len == 0) try T.expect(e.shown.change == null);
}

fn read(t: *TestEnv, reg: *const Registry, path: []const u8) !void {
    const args = try std.json.Stringify.valueAlloc(t.ctx.arena, .{ .path = path }, .{});
    try T.expectEqual(chat.ToolStatus.ok, reg.execute(&t.ctx, .{ .id = "r", .name = "read", .args_json = args }).status);
}

test "LA R2: edit's summary counts added and removed lines" {
    const t = try TestEnv.init(32768);
    defer t.deinit();
    const reg = Registry.init(&file_tools.list);
    try t.writeProjectFile("f.txt", "a\nb\nc\nd\n");
    try read(t, &reg, "f.txt");
    const e = reg.executeShown(&t.ctx, .{ .id = "1", .name = "edit", .args_json = "{\"path\":\"f.txt\",\"old_string\":\"b\\nc\\n\",\"new_string\":\"B\\nC\\nD\\n\"}" });
    try T.expectEqual(chat.ToolStatus.ok, e.result.status);
    try T.expectEqualStrings("+3 \u{2212}2", e.shown.summary);
    const c = e.shown.change.?;
    try T.expectEqual(@as(u32, 3), c.added);
    try T.expectEqual(@as(u32, 2), c.removed);
    try T.expectEqual(@as(usize, 1), c.paths.len);
    try T.expectEqualStrings("f.txt", c.paths[0]);
    // An absolute path is named from the project's root too.
    const abs = try std.fs.path.join(t.ctx.arena, &.{ t.root, "f.txt" });
    const args = try std.json.Stringify.valueAlloc(t.ctx.arena, .{ .path = abs, .old_string = "D\n", .new_string = "" }, .{});
    const e2 = reg.executeShown(&t.ctx, .{ .id = "2", .name = "edit", .args_json = args });
    try T.expectEqualStrings("+0 \u{2212}1", e2.shown.summary);
    try T.expectEqualStrings("f.txt", e2.shown.change.?.paths[0]);
    try T.expectEqualStrings("a\nB\nC\nd\n", try t.readProjectFile("f.txt"));
}

test "LA R2: write says new for a file it creates, and counts the lines of one it replaces" {
    const t = try TestEnv.init(32768);
    defer t.deinit();
    const reg = Registry.init(&file_tools.list);
    const e = reg.executeShown(&t.ctx, .{ .id = "1", .name = "write", .args_json = "{\"path\":\"d/new.txt\",\"content\":\"a\\nb\\nc\"}" });
    try T.expectEqual(chat.ToolStatus.ok, e.result.status);
    try T.expectEqualStrings("new, +3", e.shown.summary);
    try T.expectEqual(@as(u32, 3), e.shown.change.?.added);
    try T.expectEqual(@as(u32, 0), e.shown.change.?.removed);
    try T.expectEqualStrings("d/new.txt", e.shown.change.?.paths[0]);
    // Its own write counts as a read.
    try expectShown(t, &reg, "write", "{\"path\":\"d/new.txt\",\"content\":\"a\\nx\\nc\"}", .ok, "+1 \u{2212}1");
    try T.expectEqualStrings("a\nx\nc", try t.readProjectFile("d/new.txt"));
}

test "LA R2: apply_patch counts every file: <n> files +a −r, 1 file for one" {
    const t = try TestEnv.init(32768);
    defer t.deinit();
    const reg = Registry.init(&file_tools.list);
    try t.writeProjectFile("old.txt", "bye\n");
    try t.writeProjectFile("m.txt", "1\n2\n");
    try t.writeProjectFile("src.txt", "s\n");
    for ([_][]const u8{ "old.txt", "m.txt", "src.txt" }) |p| try read(t, &reg, p);
    const e = reg.executeShown(&t.ctx, .{ .id = "1", .name = "apply_patch", .args_json = "{\"patch\":\"*** Begin Patch\\n*** Add File: d/new.txt\\n+hi\\n*** Delete File: old.txt\\n*** Update File: m.txt\\n@@\\n-2\\n+two\\n*** Update File: src.txt\\n*** Move to: dst/moved.txt\\n@@\\n-s\\n+S\\n*** End Patch\"}" });
    try T.expectEqual(chat.ToolStatus.ok, e.result.status);
    // Add +1, delete −1, update +1 −1, move +1 −1.
    try T.expectEqualStrings("4 files +3 \u{2212}3", e.shown.summary);
    const c = e.shown.change.?;
    try T.expectEqual(@as(u32, 3), c.added);
    try T.expectEqual(@as(u32, 3), c.removed);
    try T.expectEqual(@as(usize, 4), c.paths.len);
    for ([_][]const u8{ "d/new.txt", "old.txt", "m.txt", "src.txt" }, c.paths) |want, got| try T.expectEqualStrings(want, got);
    try expectShown(t, &reg, "apply_patch", "{\"patch\":\"*** Begin Patch\\n*** Update File: d/new.txt\\n@@\\n-hi\\n+ho\\n*** End Patch\"}", .ok, "1 file +1 \u{2212}1");
}

test "LA R2: a failed edit, write or apply_patch has no summary" {
    const t = try TestEnv.init(32768);
    defer t.deinit();
    const reg = Registry.init(&file_tools.list);
    try t.writeProjectFile("f.txt", "x\n");
    // Not read first: each is refused.
    try expectShown(t, &reg, "edit", "{\"path\":\"f.txt\",\"old_string\":\"x\",\"new_string\":\"y\"}", .failed, "");
    try expectShown(t, &reg, "write", "{\"path\":\"f.txt\",\"content\":\"y\"}", .failed, "");
    try expectShown(t, &reg, "apply_patch", "{\"patch\":\"*** Begin Patch\\n*** Update File: f.txt\\n@@\\n-x\\n+y\\n*** End Patch\"}", .failed, "");
    try T.expectEqualStrings("x\n", try t.readProjectFile("f.txt"));
}

test "LA R2: apply_patch's delete of a symlink removes no lines, as its card shows none" {
    const t = try TestEnv.init(32768);
    defer t.deinit();
    const reg = Registry.init(&file_tools.list);
    try t.writeProjectFile("target.txt", "a\nb\n");
    try t.tmp.dir.symLink(t.ctx.io, "target.txt", "repo/link.txt", .{});
    try read(t, &reg, "link.txt");
    try expectShown(t, &reg, "apply_patch", "{\"patch\":\"*** Begin Patch\\n*** Delete File: link.txt\\n*** End Patch\"}", .ok, "1 file +0 \u{2212}0");
    try T.expectEqualStrings("a\nb\n", try t.readProjectFile("target.txt"));
}
