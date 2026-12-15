//! `skill` (M2c R29): loads a skill that the system prompt lists, by name. It reads `SKILL.md`
//! again, so that an edit since the conversation began counts, and gives its folder, where the
//! skill's other files are. Reads in that folder run without asking (R32).
const std = @import("std");
const shared = @import("../shared/shared.zig");
const skills = @import("../skills/skills.zig");
const tool_mod = @import("tool.zig");
const Context = tool_mod.Context;
const Output = tool_mod.Output;
const Tool = tool_mod.Tool;

/// Most names listed in a failed result.
pub const max_listed = 50;
/// Most bytes of a name the model sent that a message repeats.
const max_shown_name = 100;

pub const tool: Tool = .{
    .name = "skill",
    .description = "Loads a skill from the system prompt's list of skills: its instructions and the folder that holds its other files. Call it with the skill's name before a task that its description matches.",
    .schema_json = "{\"type\":\"object\",\"properties\":{\"name\":{\"type\":\"string\"}},\"required\":[\"name\"]}",
    .effect = .read,
    .run = run,
};

fn run(ctx: *Context, args: std.json.Value) anyerror!Output {
    try tool_mod.checkRefused(ctx);
    const a = try tool_mod.decodeArgs(struct { name: []const u8 }, ctx, args);
    const set = ctx.skills orelse return failed("no skills are installed");
    if (set.skills.len == 0) return failed("no skills are installed");
    const name = tool_mod.sanitized(ctx.arena, try shared.sanitize.line(ctx.arena, a.name), max_shown_name);
    const s = set.get(a.name) orelse
        return failed(try std.fmt.allocPrint(ctx.arena, "no skill named \"{s}\"; the skills are: {s}", .{ name, try known(ctx.arena, set) }));
    return switch (try skills.load(ctx.arena, ctx.io, s)) {
        .body => |body| .{ .text = try std.fmt.allocPrint(ctx.arena, "skill folder: {s}\n\n{s}", .{ s.dir, body }) },
        .failed => |why| failed(try std.fmt.allocPrint(ctx.arena, "skill \"{s}\" could not be read: {s}; the skills are: {s}", .{ name, why, try known(ctx.arena, set) })),
    };
}

fn failed(text: []const u8) Output {
    return .{ .text = text, .status = .failed };
}

/// "a, b, c", at most `max_listed` names, then ", …".
fn known(arena: std.mem.Allocator, set: *const skills.Set) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (set.skills, 0..) |s, i| {
        if (i == max_listed) {
            try out.appendSlice(arena, ", …");
            break;
        }
        if (i > 0) try out.appendSlice(arena, ", ");
        try out.appendSlice(arena, s.name);
    }
    return out.items;
}

const registry = @import("registry.zig");
const chat = shared.chat;

fn call(t: *registry.TestEnv, args_json: []const u8) chat.ToolResult {
    return registry.Registry.init(&.{tool}).execute(&t.ctx, .{ .id = "1", .name = "skill", .args_json = args_json });
}

test "R29: the body without front matter, after the skill's folder; read fresh each time" {
    const t = try registry.TestEnv.init(32768);
    defer t.deinit();
    const io = std.testing.io;
    try t.tmp.dir.createDirPath(io, "home/skills/pdf");
    try t.tmp.dir.writeFile(io, .{ .sub_path = "home/skills/pdf/SKILL.md", .data = "---\nname: pdf\ndescription: Fill PDF forms\n---\n\nUse forms.md.\n" });
    var set = try skills.find(std.testing.allocator, io, try std.fs.path.join(t.ctx.arena, &.{ t.base, "home" }), t.root);
    defer set.deinit();
    t.ctx.skills = &set;
    const dir = try std.fs.path.join(t.ctx.arena, &.{ t.base, "home/skills/pdf" });
    const r = call(t, "{\"name\":\"pdf\"}");
    try std.testing.expectEqual(chat.ToolStatus.ok, r.status);
    try std.testing.expectEqualStrings(try std.fmt.allocPrint(t.ctx.arena, "skill folder: {s}\n\nUse forms.md.\n", .{dir}), r.content);
    try t.tmp.dir.writeFile(io, .{ .sub_path = "home/skills/pdf/SKILL.md", .data = "---\nname: pdf\ndescription: Fill PDF forms\n---\nNew.\n" });
    try std.testing.expect(std.mem.endsWith(u8, call(t, "{\"name\":\"pdf\"}").content, "\n\nNew.\n"));
    // Unreadable now: failed, with the names.
    try t.tmp.dir.deleteFile(io, "home/skills/pdf/SKILL.md");
    const gone = call(t, "{\"name\":\"pdf\"}");
    try std.testing.expectEqual(chat.ToolStatus.failed, gone.status);
    try std.testing.expectEqualStrings("skill \"pdf\" could not be read: FileNotFound; the skills are: pdf", gone.content);
}

test "R29: an unknown name lists at most 50 names; no skills, no list" {
    const t = try registry.TestEnv.init(32768);
    defer t.deinit();
    try std.testing.expectEqualStrings("no skills are installed", call(t, "{\"name\":\"x\"}").content);
    var set: skills.Set = .empty(std.testing.allocator);
    defer set.deinit();
    const a = set.arena.allocator();
    const list = try a.alloc(skills.Skill, 60);
    for (list, 0..) |*s, i| s.* = .{ .name = try std.fmt.allocPrint(a, "s{d}", .{i}), .description = "d", .dir = "/d", .file = "/d/SKILL.md", .origin = .user };
    set.skills = list;
    t.ctx.skills = &set;
    const r = call(t, "{\"name\":\"nope\\u001b[2J\"}");
    try std.testing.expectEqual(chat.ToolStatus.failed, r.status);
    try std.testing.expect(std.mem.startsWith(u8, r.content, "no skill named \"nope"));
    try std.testing.expect(std.mem.indexOf(u8, r.content, "\x1b") == null);
    try std.testing.expect(std.mem.endsWith(u8, r.content, ", s48, s49, …"));
    try std.testing.expect(std.mem.indexOf(u8, r.content, "s50") == null);
}
