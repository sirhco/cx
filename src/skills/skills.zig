//! Skills front door (M2c R25–R30): packaged instructions in `<dir>/<name>/SKILL.md`, found per
//! conversation (`find`), listed by name and description in the system prompt (`index`), and
//! loaded whole by the `skill` tool and `/<name>` (`load`, `expand`). Depends on `shared` only.
const std = @import("std");
pub const frontmatter = @import("frontmatter.zig");
pub const discover = @import("discover.zig");
pub const index = @import("index.zig");
pub const Origin = discover.Origin;
pub const Skill = discover.Skill;
pub const Set = discover.Set;
pub const find = discover.find;
pub const load = discover.load;
pub const Loaded = discover.Loaded;

/// R30: `<skill name="<name>">\n<body>\n</skill>` then, when `text` is not blank, "\n\n" and `text`.
pub fn expand(a: std.mem.Allocator, name: []const u8, body: []const u8, text: []const u8) error{OutOfMemory}![]const u8 {
    const b = std.mem.trimEnd(u8, body, "\r\n");
    const blank = std.mem.trim(u8, text, &std.ascii.whitespace).len == 0;
    return std.fmt.allocPrint(a, "<skill name=\"{s}\">\n{s}\n</skill>{s}{s}", .{ name, b, if (blank) "" else "\n\n", if (blank) "" else text });
}

test "R30: a skill's body wrapped, then what the user typed" {
    const gpa = std.testing.allocator;
    const with = try expand(gpa, "pdf", "Do it.\n", "fill form.pdf");
    defer gpa.free(with);
    try std.testing.expectEqualStrings("<skill name=\"pdf\">\nDo it.\n</skill>\n\nfill form.pdf", with);
    const without = try expand(gpa, "pdf", "Do it.", "  ");
    defer gpa.free(without);
    try std.testing.expectEqualStrings("<skill name=\"pdf\">\nDo it.\n</skill>", without);
}

test {
    std.testing.refAllDecls(@This());
    _ = @import("frontmatter.zig");
    _ = @import("discover.zig");
    _ = @import("index.zig");
}
