//! Keys at the top of a config layer that cx does not know. They change nothing, so a
//! misspelled `permissions` would lose its rules without a word.
const std = @import("std");
const shared = @import("../shared/shared.zig");
const types = @import("types.zig");

pub const Unknown = struct { source: []const u8, name: []const u8 };

const max_warnings = 20;
const max_shown_bytes = 80;

/// Adds what is unknown in `layer` to `list`.
pub fn collect(a: std.mem.Allocator, layer: std.json.Value, source: []const u8, list: *std.ArrayList(Unknown)) error{OutOfMemory}!void {
    for (layer.object.keys()) |name| {
        if (list.items.len > max_warnings) return; // enough to say that there are more
        if (!known(name)) try list.append(a, .{ .source = source, .name = name });
    }
}

pub fn warn(a: std.mem.Allocator, lists: []const []const Unknown, warnings: *std.ArrayList([]const u8)) error{OutOfMemory}!void {
    var n: usize = 0;
    for (lists) |list| for (list) |u| {
        n += 1;
        if (n > max_warnings) return warnings.append(a, try std.fmt.allocPrint(a, "{s}: more unknown keys; only the first {d} are shown", .{ u.source, max_warnings }));
        const meant: []const u8 = for ([_][]const u8{ "permissions", "permission_mode" }) |k| {
            if (resembles(u.name, k)) break try std.fmt.allocPrint(a, "; did you mean \"{s}\"?", .{k});
        } else "";
        try warnings.append(a, try std.fmt.allocPrint(a, "{s}: unknown key \"{s}\" is ignored{s}", .{ u.source, try shown(a, u.name), meant }));
    };
}

fn known(name: []const u8) bool {
    if (std.mem.eql(u8, name, "$schema")) return true;
    for (@typeInfo(types.Config).@"struct".field_names) |f| if (std.mem.eql(u8, f, name)) return true;
    return false;
}

/// Apart from the case, at most one letter is missing, extra or another.
fn resembles(x: []const u8, y: []const u8) bool {
    const short = @min(x.len, y.len);
    var same: usize = 0;
    while (same < short and std.ascii.toLower(x[same]) == std.ascii.toLower(y[same])) same += 1;
    var end: usize = 0;
    while (end < short - same and std.ascii.toLower(x[x.len - 1 - end]) == std.ascii.toLower(y[y.len - 1 - end])) end += 1;
    return @max(x.len, y.len) - same - end <= 1;
}

/// Text of a config file for a message: in one line, safe for a terminal, and not long.
pub fn shown(a: std.mem.Allocator, text: []const u8) error{OutOfMemory}![]const u8 {
    const safe = try shared.sanitize.line(a, text);
    if (safe.len <= max_shown_bytes) return safe;
    var n: usize = max_shown_bytes;
    while (safe[n] & 0xc0 == 0x80) n -= 1;
    return std.mem.concat(a, u8, &.{ safe[0..n], "…" });
}

test "what resembles a key" {
    for ([_][]const u8{ "permission", "Permissions", "permisions", "ppermissions", "permissionss", "permissionz", "PERMISSION" }) |n| try std.testing.expect(resembles(n, "permissions"));
    for ([_][]const u8{ "", "p", "perm", "permiss", "model", "Permissionsss" }) |n| try std.testing.expect(!resembles(n, "permissions"));
    for ([_][]const u8{ "permissionMode", "permission-mode", "permission_mod" }) |n| try std.testing.expect(resembles(n, "permission_mode") and !resembles(n, "permissions"));
}
