//! `hooks` of one config layer (M2c R1–R4), in Claude Code's shape: an object whose keys are
//! event names, each a list of `{"matcher"?, "hooks": [{"type": "command", "command", "timeout"?}]}`.
//! The key is taken out of the layer before anything else looks at it. The user's hooks and the
//! project's stay in two lists, each in the order of the layers. What is wrong in the user's is
//! a config error; in a project's it is skipped with a warning, so a project never keeps cx from
//! starting through `hooks`.
const std = @import("std");
const shared = @import("../shared/shared.zig");
const keys = @import("keys.zig");

pub const Event = enum { SessionStart, UserPromptSubmit, PreToolUse, PostToolUse, PreCompact, Stop, Notification, SubagentStop };

pub const Hook = struct {
    event: Event,
    /// "" when absent; "" and "*" match every tool.
    matcher: []const u8 = "",
    command: []const u8,
    timeout_s: u32 = default_timeout_s,
    /// The config file (absolute path) or "CX_CONFIG_CONTENT".
    source: []const u8,
};

pub const max_hooks = 100;
pub const max_command_bytes = 4096;
pub const default_timeout_s = 60;
pub const min_timeout_s = 1;
pub const max_timeout_s = 600;

/// One list (the user's or the project's) across its layers.
pub const List = struct { items: std.ArrayList(Hook) = .empty, said_type: bool = false, said_surplus: bool = false };

/// For a config error: the key, and what is wrong.
pub const Problem = struct { key: []const u8 = "hooks", text: []const u8 = "" };

/// Whether a tool event (PreToolUse, PostToolUse): only those use matchers.
pub fn isToolEvent(e: Event) bool {
    return e == .PreToolUse or e == .PostToolUse;
}

/// The regex a matcher compiles to: `^(?:<matcher>)$`; null for "", "*" (match all).
pub fn anchored(a: std.mem.Allocator, matcher: []const u8) error{OutOfMemory}!?[]const u8 {
    if (matcher.len == 0 or std.mem.eql(u8, matcher, "*")) return null;
    return try std.mem.concat(a, u8, &.{ "^(?:", matcher, ")$" });
}

/// Adds the hooks of a user's layer to `list`. A `type` other than "command" is skipped with one
/// warning for the list; anything else that is wrong is `error.Invalid`, with `problem` set.
pub fn takeUser(a: std.mem.Allocator, layer: *std.json.Value, source: []const u8, list: *List, warnings: *std.ArrayList([]const u8), problem: *Problem) error{ OutOfMemory, Invalid }!void {
    const v = (layer.object.fetchOrderedRemove("hooks") orelse return).value;
    if (v != .object) {
        problem.text = "expected an object of event names";
        return error.Invalid;
    }
    var it = v.object.iterator();
    while (it.next()) |e| {
        const event = std.meta.stringToEnum(Event, e.key_ptr.*) orelse {
            problem.text = try std.fmt.allocPrint(a, "unknown event \"{s}\"", .{try keys.shown(a, e.key_ptr.*)});
            return error.Invalid;
        };
        const groups = e.value_ptr.*;
        if (groups != .array) {
            problem.text = try std.fmt.allocPrint(a, "{t}: expected a list", .{event});
            return error.Invalid;
        }
        for (groups.array.items, 1..) |group, g| {
            var why: []const u8 = "";
            var found: std.ArrayList(Hook) = .empty;
            var skipped_type = false;
            if (!try parseGroup(a, event, group, source, &found, &skipped_type, &why)) {
                problem.text = try std.fmt.allocPrint(a, "{t} entry {d}: {s}", .{ event, g, why });
                return error.Invalid;
            }
            if (skipped_type) try sayType(a, list, warnings, source);
            if (list.items.items.len + found.items.len > max_hooks) {
                problem.text = try std.fmt.allocPrint(a, "more than {d} hooks", .{max_hooks});
                return error.Invalid;
            }
            try list.items.appendSlice(a, found.items);
        }
    }
}

/// The same for a project's layer, which has no errors, only warnings naming the file.
pub fn takeProject(a: std.mem.Allocator, layer: *std.json.Value, source: []const u8, list: *List, warnings: *std.ArrayList([]const u8)) error{OutOfMemory}!void {
    const v = (layer.object.fetchOrderedRemove("hooks") orelse return).value;
    if (v != .object) return warn(a, warnings, source, "hooks is not an object of event names; its hooks do not run", .{});
    var broken: usize = 0;
    var first_why: []const u8 = "";
    var it = v.object.iterator();
    while (it.next()) |e| {
        const event = std.meta.stringToEnum(Event, e.key_ptr.*) orelse {
            if (broken == 0) first_why = try std.fmt.allocPrint(a, "unknown event \"{s}\"", .{try keys.shown(a, e.key_ptr.*)});
            broken += 1;
            continue;
        };
        const groups = e.value_ptr.*;
        if (groups != .array) {
            if (broken == 0) first_why = try std.fmt.allocPrint(a, "{t}: expected a list", .{event});
            broken += 1;
            continue;
        }
        for (groups.array.items, 1..) |group, g| {
            var why: []const u8 = "";
            var found: std.ArrayList(Hook) = .empty;
            var skipped_type = false;
            if (!try parseGroup(a, event, group, source, &found, &skipped_type, &why)) {
                if (broken == 0) first_why = try std.fmt.allocPrint(a, "{t} entry {d}: {s}", .{ event, g, why });
                broken += 1;
                continue;
            }
            if (skipped_type) try sayType(a, list, warnings, source);
            for (found.items) |h| {
                if (list.items.items.len >= max_hooks) {
                    if (!list.said_surplus) try warn(a, warnings, source, "more than {d} hooks in the project; the rest do not run", .{max_hooks});
                    list.said_surplus = true;
                    break;
                }
                try list.items.append(a, h);
            }
        }
    }
    if (broken == 1) try warn(a, warnings, source, "skipped 1 hooks entry that cx does not understand ({s})", .{first_why});
    if (broken > 1) try warn(a, warnings, source, "skipped {d} hooks entries that cx does not understand (the first: {s})", .{ broken, first_why });
}

fn sayType(a: std.mem.Allocator, list: *List, warnings: *std.ArrayList([]const u8), source: []const u8) !void {
    if (list.said_type) return;
    list.said_type = true;
    try warn(a, warnings, source, "hooks of a type other than \"command\" are skipped", .{});
}

fn warn(a: std.mem.Allocator, warnings: *std.ArrayList([]const u8), source: []const u8, comptime fmt: []const u8, args: anytype) !void {
    try warnings.append(a, try std.fmt.allocPrint(a, "{s}: " ++ fmt, .{source} ++ args));
}

/// One `{"matcher"?, "hooks": [...]}`. False with `why` set when it is invalid; then `found`
/// holds nothing that may be used. `skipped_type`: a hook had another `type`.
fn parseGroup(a: std.mem.Allocator, event: Event, group: std.json.Value, source: []const u8, found: *std.ArrayList(Hook), skipped_type: *bool, why: *[]const u8) error{OutOfMemory}!bool {
    if (group != .object) {
        why.* = "expected an object with \"hooks\"";
        return false;
    }
    var matcher: []const u8 = "";
    if (group.object.get("matcher")) |m| {
        if (m != .string) {
            why.* = "matcher must be a string";
            return false;
        }
        matcher = m.string;
        // R4: only tool events use it, and only there can it be wrong.
        if (isToolEvent(event)) if (try anchored(a, matcher)) |pattern| {
            var re = shared.regex.compile(a, pattern) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                error.InvalidPattern, error.PatternTooLong => {
                    why.* = try std.fmt.allocPrint(a, "matcher \"{s}\" is not a valid regular expression", .{try keys.shown(a, matcher)});
                    return false;
                },
            };
            re.deinit(a);
        };
    }
    const list = group.object.get("hooks") orelse {
        why.* = "\"hooks\" is missing";
        return false;
    };
    if (list != .array) {
        why.* = "\"hooks\" must be a list";
        return false;
    }
    for (list.array.items, 1..) |h, n| {
        if (h != .object) {
            why.* = try std.fmt.allocPrint(a, "hook {d}: expected an object", .{n});
            return false;
        }
        const t = h.object.get("type") orelse {
            why.* = try std.fmt.allocPrint(a, "hook {d}: \"type\" is missing", .{n});
            return false;
        };
        if (t != .string) {
            why.* = try std.fmt.allocPrint(a, "hook {d}: type must be a string", .{n});
            return false;
        }
        if (!std.mem.eql(u8, t.string, "command")) {
            skipped_type.* = true;
            continue;
        }
        const c = h.object.get("command") orelse {
            why.* = try std.fmt.allocPrint(a, "hook {d}: \"command\" is missing", .{n});
            return false;
        };
        if (c != .string or std.mem.trim(u8, c.string, &std.ascii.whitespace).len == 0) {
            why.* = try std.fmt.allocPrint(a, "hook {d}: command must be a string that is not empty", .{n});
            return false;
        }
        if (c.string.len > max_command_bytes) {
            why.* = try std.fmt.allocPrint(a, "hook {d}: command is longer than {d} bytes", .{ n, max_command_bytes });
            return false;
        }
        var timeout: u32 = default_timeout_s;
        if (h.object.get("timeout")) |x| {
            const ok = x == .integer and x.integer >= min_timeout_s and x.integer <= max_timeout_s;
            if (!ok) {
                why.* = try std.fmt.allocPrint(a, "hook {d}: timeout must be a whole number of seconds from {d} to {d}", .{ n, min_timeout_s, max_timeout_s });
                return false;
            }
            timeout = @intCast(x.integer);
        }
        try found.append(a, .{ .event = event, .matcher = matcher, .command = c.string, .timeout_s = timeout, .source = source });
    }
    return true;
}

test "R1: Claude Code's hooks block, pasted as it is, is taken" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text =
        \\{"hooks": {
        \\  "PreToolUse": [
        \\    {"matcher": "Bash", "hooks": [{"type": "command", "command": "/home/u/.claude/check.sh"}]},
        \\    {"matcher": "Edit|Write", "hooks": [{"type": "command", "command": "npx prettier --check", "timeout": 30}]}
        \\  ],
        \\  "PostToolUse": [{"matcher": "", "hooks": [{"type": "command", "command": "echo done"}]}],
        \\  "UserPromptSubmit": [{"hooks": [{"type": "command", "command": "date"}]}],
        \\  "SessionStart": [{"matcher": "startup", "hooks": [{"type": "command", "command": "git status"}]}],
        \\  "Stop": [{"hooks": [{"type": "command", "command": "say done"}]}],
        \\  "Notification": [{"hooks": [{"type": "command", "command": "notify-send cx"}]}],
        \\  "PreCompact": [{"matcher": "auto", "hooks": [{"type": "command", "command": "true"}]}],
        \\  "SubagentStop": [{"hooks": [{"type": "command", "command": "true"}]}]
        \\}}
    ;
    var layer = try std.json.parseFromSliceLeaky(std.json.Value, a, text, .{});
    var list: List = .{};
    var warnings: std.ArrayList([]const u8) = .empty;
    var problem: Problem = .{};
    try takeUser(a, &layer, "home/config.jsonc", &list, &warnings, &problem);
    try std.testing.expectEqual(@as(usize, 0), layer.object.count());
    try std.testing.expectEqual(@as(usize, 0), warnings.items.len);
    const got = list.items.items;
    try std.testing.expectEqual(@as(usize, 9), got.len);
    try std.testing.expectEqual(Event.PreToolUse, got[0].event);
    try std.testing.expectEqualStrings("Bash", got[0].matcher);
    try std.testing.expectEqual(@as(u32, 60), got[0].timeout_s);
    try std.testing.expectEqualStrings("Edit|Write", got[1].matcher);
    try std.testing.expectEqual(@as(u32, 30), got[1].timeout_s);
    try std.testing.expectEqualStrings("home/config.jsonc", got[1].source);
    try std.testing.expectEqual(Event.SubagentStop, got[8].event);
}

test "R3: caps of commands, timeouts and other types, user and project" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const C = struct { []const u8, []const u8 };
    const long = "\"" ++ shared.text.repeat("x", max_command_bytes + 1) ++ "\"";
    for ([_]C{
        .{ "{\"hooks\":{\"Stop\":[{\"hooks\":[{\"type\":\"command\",\"command\":" ++ long ++ "}]}]}}", "Stop entry 1: hook 1: command is longer than 4096 bytes" },
        .{ "{\"hooks\":{\"Stop\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"x\",\"timeout\":0}]}]}}", "Stop entry 1: hook 1: timeout must be a whole number of seconds from 1 to 600" },
        .{ "{\"hooks\":{\"Stop\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"x\",\"timeout\":601}]}]}}", "Stop entry 1: hook 1: timeout must be a whole number of seconds from 1 to 600" },
        .{ "{\"hooks\":{\"Stop\":[{\"hooks\":[{\"type\":\"command\",\"command\":\"x\",\"timeout\":1.5}]}]}}", "Stop entry 1: hook 1: timeout must be a whole number of seconds from 1 to 600" },
        .{ "{\"hooks\":{\"Stop\":[{\"hooks\":[{\"type\":\"command\",\"command\":\" \"}]}]}}", "Stop entry 1: hook 1: command must be a string that is not empty" },
        .{ "{\"hooks\":{\"Stopp\":[]}}", "unknown event \"Stopp\"" },
        .{ "{\"hooks\":[]}", "expected an object of event names" },
        .{ "{\"hooks\":{\"Stop\":{}}}", "Stop: expected a list" },
        .{ "{\"hooks\":{\"Stop\":[{\"command\":\"x\"}]}}", "Stop entry 1: \"hooks\" is missing" },
    }) |c| {
        errdefer std.debug.print("{s}\n", .{c[1]});
        var layer = try std.json.parseFromSliceLeaky(std.json.Value, a, c[0], .{});
        var list: List = .{};
        var warnings: std.ArrayList([]const u8) = .empty;
        var problem: Problem = .{};
        try std.testing.expectError(error.Invalid, takeUser(a, &layer, "u", &list, &warnings, &problem));
        try std.testing.expectEqualStrings(c[1], problem.text);
        // In a project the same is skipped with a warning naming the file, and nothing else.
        var p_layer = try std.json.parseFromSliceLeaky(std.json.Value, a, c[0], .{});
        var p_list: List = .{};
        var p_warnings: std.ArrayList([]const u8) = .empty;
        try takeProject(a, &p_layer, "/repo/cx.jsonc", &p_list, &p_warnings);
        try std.testing.expectEqual(@as(usize, 0), p_list.items.items.len);
        try std.testing.expectEqual(@as(usize, 1), p_warnings.items.len);
        try std.testing.expect(std.mem.startsWith(u8, p_warnings.items[0], "/repo/cx.jsonc: "));
    }
    // A timeout at the edges is kept.
    for ([_]u32{ 1, 600 }) |s| {
        var layer = try std.json.parseFromSliceLeaky(std.json.Value, a, try std.fmt.allocPrint(a, "{{\"hooks\":{{\"Stop\":[{{\"hooks\":[{{\"type\":\"command\",\"command\":\"x\",\"timeout\":{d}}}]}}]}}}}", .{s}), .{});
        var list: List = .{};
        var warnings: std.ArrayList([]const u8) = .empty;
        var problem: Problem = .{};
        try takeUser(a, &layer, "u", &list, &warnings, &problem);
        try std.testing.expectEqual(s, list.items.items[0].timeout_s);
    }
    // `type: "prompt"`: skipped with one warning for the list, also in the user's config.
    for ([_]bool{ false, true }) |project| {
        var list: List = .{};
        var warnings: std.ArrayList([]const u8) = .empty;
        for (0..2) |_| {
            var layer = try std.json.parseFromSliceLeaky(std.json.Value, a, "{\"hooks\":{\"Stop\":[{\"hooks\":[{\"type\":\"prompt\",\"prompt\":\"x\"},{\"type\":\"command\",\"command\":\"y\"}]}]}}", .{});
            var problem: Problem = .{};
            if (project) try takeProject(a, &layer, "p", &list, &warnings) else try takeUser(a, &layer, "u", &list, &warnings, &problem);
        }
        try std.testing.expectEqual(@as(usize, 2), list.items.items.len);
        try std.testing.expectEqual(@as(usize, 1), warnings.items.len);
        try std.testing.expect(std.mem.endsWith(u8, warnings.items[0], "hooks of a type other than \"command\" are skipped"));
    }
}

test "R3: at most 100 hooks in a list: an error for the user, the rest skipped for a project" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var text: std.ArrayList(u8) = .empty;
    try text.appendSlice(a, "{\"hooks\":{\"Stop\":[{\"hooks\":[");
    for (0..max_hooks + 1) |i| try text.print(a, "{s}{{\"type\":\"command\",\"command\":\"echo {d}\"}}", .{ if (i > 0) "," else "", i });
    try text.appendSlice(a, "]}]}}");
    {
        var layer = try std.json.parseFromSliceLeaky(std.json.Value, a, text.items, .{});
        var list: List = .{};
        var warnings: std.ArrayList([]const u8) = .empty;
        var problem: Problem = .{};
        try std.testing.expectError(error.Invalid, takeUser(a, &layer, "u", &list, &warnings, &problem));
        try std.testing.expectEqualStrings("more than 100 hooks", problem.text);
    }
    var list: List = .{};
    var warnings: std.ArrayList([]const u8) = .empty;
    // Twice: the cap holds across layers, and the warning is said once.
    for (0..2) |_| {
        var layer = try std.json.parseFromSliceLeaky(std.json.Value, a, text.items, .{});
        try takeProject(a, &layer, "p", &list, &warnings);
    }
    try std.testing.expectEqual(@as(usize, max_hooks), list.items.items.len);
    try std.testing.expectEqualStrings("echo 99", list.items.items[99].command);
    try std.testing.expectEqual(@as(usize, 1), warnings.items.len);
    try std.testing.expectEqualStrings("p: more than 100 hooks in the project; the rest do not run", warnings.items[0]);
}

test "R4: matchers are regular expressions of the grep dialect, checked for tool events only" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const C = struct { []const u8, []const u8, bool };
    for ([_]C{
        .{ "PreToolUse", "Bash", true },
        .{ "PreToolUse", "shell", true },
        .{ "PostToolUse", "Edit|Write", true },
        .{ "PreToolUse", ".*", true },
        .{ "PreToolUse", "", true },
        .{ "PreToolUse", "*", true },
        .{ "PreToolUse", "Bas", true },
        .{ "PreToolUse", "(", false },
        .{ "PostToolUse", "a{2}", false },
        // Ignored for other events, so never wrong there.
        .{ "SessionStart", "(", true },
    }) |c| {
        errdefer std.debug.print("{s} {s}\n", .{ c[0], c[1] });
        const text = try std.fmt.allocPrint(a, "{{\"hooks\":{{\"{s}\":[{{\"matcher\":\"{s}\",\"hooks\":[{{\"type\":\"command\",\"command\":\"x\"}}]}}]}}}}", .{ c[0], c[1] });
        var layer = try std.json.parseFromSliceLeaky(std.json.Value, a, text, .{});
        var list: List = .{};
        var warnings: std.ArrayList([]const u8) = .empty;
        var problem: Problem = .{};
        if (c[2]) {
            try takeUser(a, &layer, "u", &list, &warnings, &problem);
            try std.testing.expectEqualStrings(c[1], list.items.items[0].matcher);
        } else {
            try std.testing.expectError(error.Invalid, takeUser(a, &layer, "u", &list, &warnings, &problem));
            try std.testing.expect(std.mem.endsWith(u8, problem.text, "is not a valid regular expression"));
        }
    }
    try std.testing.expectEqual(null, try anchored(a, ""));
    try std.testing.expectEqual(null, try anchored(a, "*"));
    try std.testing.expectEqualStrings("^(?:Edit|Write)$", (try anchored(a, "Edit|Write")).?);
}

test "fuzz: hook_config" {
    try std.testing.fuzz({}, struct {
        fn one(_: void, smith: *std.testing.Smith) !void {
            var buf: [4096]u8 = undefined;
            const bytes = buf[0..smith.slice(&buf)];
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            const v = std.json.parseFromSliceLeaky(std.json.Value, a, bytes, .{}) catch return;
            var layer: std.json.Value = .{ .object = .empty };
            try layer.object.put(a, "hooks", v);
            var list: List = .{};
            var warnings: std.ArrayList([]const u8) = .empty;
            try takeProject(a, &layer, "p", &list, &warnings);
            try std.testing.expect(layer.object.count() == 0 and list.items.items.len <= max_hooks);
            try std.testing.expect(warnings.items.len <= 3);
            for (list.items.items) |h| {
                try std.testing.expect(h.command.len > 0 and h.command.len <= max_command_bytes);
                try std.testing.expect(h.timeout_s >= min_timeout_s and h.timeout_s <= max_timeout_s);
            }
            // What a project may hold, the user may hold too, or it is an error.
            var again: std.json.Value = .{ .object = .empty };
            try again.object.put(a, "hooks", v);
            var user: List = .{};
            var problem: Problem = .{};
            takeUser(a, &again, "u", &user, &warnings, &problem) catch |e| {
                try std.testing.expect(e == error.Invalid and problem.text.len > 0);
                return;
            };
            try std.testing.expectEqual(list.items.items.len, user.items.items.len);
        }
    }.one, .{ .corpus = &.{@import("fuzz_seed").slice("{\"PreToolUse\":[{\"matcher\":\"Bash|Edit\",\"hooks\":[{\"type\":\"command\",\"command\":\"./check.sh\",\"timeout\":5}]}],\"Stop\":[{\"hooks\":[{\"type\":\"prompt\"},{\"type\":\"command\",\"command\":\"true\"}]}]}")} });
}
