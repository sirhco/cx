//! Agent files (M3b R4): the front matter keys over `skills.frontmatter.Fields`, the three
//! forms of `tools`, and `permissions` as one line of JSON. A file is outside bytes: nothing
//! here fails on any input but for memory.
const std = @import("std");
const skills = @import("../skills/skills.zig");
const config = @import("../config/config.zig");
const defs = @import("defs.zig");
const fm = skills.frontmatter;

pub const no_block = fm.no_block;
pub const unclosed_block = fm.unclosed_block;
pub const unclosed_quote = fm.unclosed_quote;
pub const bad_tools = "tools must be a list: [a, b], lines of - a, or a, b";
pub const bad_permissions = "permissions must be a JSON array on one line";
pub const bad_steps = defs.bad_steps;
pub const bad_hidden = "hidden must be true or false";

pub const Parsed = union(enum) { ok: defs.Def, bad: []const u8 };

const Key = enum { name, description, mode, model, tools, permissions, steps, hidden };

/// The definition in `text`. `stem`: the file's name without `.md`, the name when the front
/// matter has none. `source`: the file as shown. Unknown keys are ignored (Claude Code's
/// `color`, …); the body, without leading blank lines, is the prompt.
pub fn parse(a: std.mem.Allocator, text: []const u8, stem: []const u8, source: []const u8) error{OutOfMemory}!Parsed {
    var s = switch (fm.open(text)) {
        .none => return .{ .bad = no_block },
        .unclosed => return .{ .bad = unclosed_block },
        .some => |x| x,
    };
    s.fields.dash_items = true;
    var d: defs.Def = .{ .name = stem, .source = source, .prompt = s.body };
    var keys: std.ArrayList([]const u8) = .empty;
    while (s.fields.next()) |f| {
        const key = std.meta.stringToEnum(Key, f.key) orelse continue;
        try keys.append(a, f.key);
        switch (key) {
            .tools => d.tools = try toolList(a, f) orelse return .{ .bad = bad_tools },
            .permissions => {
                const v = std.json.parseFromSliceLeaky(std.json.Value, a, f.head, .{}) catch |e| switch (e) {
                    error.OutOfMemory => return error.OutOfMemory,
                    else => return .{ .bad = bad_permissions },
                };
                if (f.more.len > 0 and std.mem.trim(u8, f.more, " \t\r\n").len > 0) return .{ .bad = bad_permissions };
                var reason: []const u8 = "";
                d.rules = try config.agent_rules.parseRules(a, v, source, &reason) orelse return .{ .bad = reason };
            },
            else => {
                const v = try f.value(a) orelse return .{ .bad = unclosed_quote };
                switch (key) {
                    .name => d.name = v,
                    .description => d.description = v,
                    .mode => d.mode = v,
                    .model => d.model = v,
                    .steps => d.steps = std.fmt.parseInt(i64, v, 10) catch return .{ .bad = bad_steps },
                    .hidden => d.hidden = if (std.mem.eql(u8, v, "true")) true else if (std.mem.eql(u8, v, "false")) false else return .{ .bad = bad_hidden },
                    .tools, .permissions => unreachable,
                }
            },
        }
    }
    d.keys = keys.items;
    return .{ .ok = d };
}

/// `[a, b]`, lines of `- a`, or `a, b` (also quoted). Null: none of these.
fn toolList(a: std.mem.Allocator, f: fm.Field) error{OutOfMemory}!?[]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    if (f.head.len > 0 and f.head[0] == '[') {
        if (!std.mem.endsWith(u8, f.head, "]") or std.mem.trim(u8, f.more, " \t\r\n").len > 0) return null;
        try split(a, f.head[1 .. f.head.len - 1], &out);
        return out.items;
    }
    if (f.head.len == 0) {
        var it = std.mem.splitScalar(u8, f.more, '\n');
        while (it.next()) |raw| {
            const l = std.mem.trim(u8, raw, " \t\r");
            if (l.len == 0) continue;
            if (l[0] != '-') return null;
            const item = unquote(std.mem.trim(u8, l[1..], " \t"));
            if (item.len > 0) try out.append(a, item);
        }
        return if (out.items.len > 0) out.items else null;
    }
    const v = try f.value(a) orelse return null;
    try split(a, v, &out);
    return out.items;
}

/// Splits on commas outside of parentheses and quotes; empty items go.
fn split(a: std.mem.Allocator, text: []const u8, out: *std.ArrayList([]const u8)) error{OutOfMemory}!void {
    var depth: usize = 0;
    var quote: u8 = 0;
    var start: usize = 0;
    for (text, 0..) |c, i| {
        if (quote != 0) {
            if (c == quote) quote = 0;
            continue;
        }
        switch (c) {
            '\'', '"' => quote = c,
            '(' => depth += 1,
            ')' => depth -|= 1,
            ',' => if (depth == 0) {
                try add(a, text[start..i], out);
                start = i + 1;
            },
            else => {},
        }
    }
    try add(a, text[start..], out);
}

fn add(a: std.mem.Allocator, raw: []const u8, out: *std.ArrayList([]const u8)) error{OutOfMemory}!void {
    const item = unquote(std.mem.trim(u8, raw, " \t"));
    if (item.len > 0) try out.append(a, item);
}

fn unquote(s: []const u8) []const u8 {
    if (s.len >= 2 and (s[0] == '\'' or s[0] == '"') and s[s.len - 1] == s[0]) return std.mem.trim(u8, s[1 .. s.len - 1], " \t");
    return s;
}

fn expectOk(a: std.mem.Allocator, text: []const u8) !defs.Def {
    return switch (try parse(a, text, "stem", ".cx/agents/stem.md")) {
        .ok => |d| d,
        .bad => |why| {
            std.debug.print("{s}\n", .{why});
            return error.Bad;
        },
    };
}

test "M3b R4: an agent file's keys, body and tools forms" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const d = try expectOk(a,
        \\---
        \\name: reviewer
        \\description: "Reviews code"
        \\mode: primary
        \\model: anthropic/claude-haiku-5-5
        \\tools: Read, Grep, Bash
        \\permissions: [{"tool":"shell","pattern":"git push *","action":"deny"}]
        \\steps: 12
        \\hidden: true
        \\color: blue
        \\---
        \\
        \\
        \\Review the diff.
        \\
    );
    try std.testing.expectEqualStrings("reviewer", d.name);
    try std.testing.expectEqualStrings(".cx/agents/stem.md", d.source);
    try std.testing.expectEqualStrings("Reviews code", d.description.?);
    try std.testing.expectEqualStrings("primary", d.mode.?);
    try std.testing.expectEqualStrings("anthropic/claude-haiku-5-5", d.model.?);
    try std.testing.expectEqual(@as(usize, 3), d.tools.?.len);
    try std.testing.expectEqualStrings("Bash", d.tools.?[2]);
    try std.testing.expect(d.rules.?[0].action == .deny);
    try std.testing.expectEqual(@as(?i64, 12), d.steps);
    try std.testing.expectEqual(@as(?bool, true), d.hidden);
    try std.testing.expectEqualStrings("Review the diff.\n", d.prompt.?);
    const flow = try expectOk(a, "---\ndescription: d\ntools: [read, 'grep', \"Task(explore, general)\"]\n---\n");
    try std.testing.expectEqualStrings("grep", flow.tools.?[1]);
    try std.testing.expectEqualStrings("Task(explore, general)", flow.tools.?[2]);
    try std.testing.expectEqualStrings("stem", flow.name);
    try std.testing.expectEqualStrings("", flow.prompt.?);
    const block = try expectOk(a, "---\ndescription: d\ntools:\n  - read\n- Task(explore, general)\n\n---\nB");
    try std.testing.expectEqual(@as(usize, 2), block.tools.?.len);
    try std.testing.expectEqualStrings("Task(explore, general)", block.tools.?[1]);
    const comma = try expectOk(a, "---\ndescription: d\ntools: \"Read, Task(a, b), Bash\"\n---\n");
    try std.testing.expectEqualStrings("Task(a, b)", comma.tools.?[1]);
}

test "M3b R4, R5: what an agent file cannot be" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const C = struct { []const u8, []const u8 };
    for ([_]C{
        .{ "no block", no_block },
        .{ "---\ndescription: d\n", unclosed_block },
        .{ "---\ndescription: 'd\n---\n", unclosed_quote },
        .{ "---\ntools: [read, grep\n---\n", bad_tools },
        .{ "---\ntools:\n  read\n---\n", bad_tools },
        .{ "---\npermissions: [{\"tool\":\"read\",\n---\n", bad_permissions },
        .{ "---\npermissions: [{\"tool\":\"read\",\"action\":\"allow\"}]\n---\n", "an agent's rules can only ask or deny" },
        .{ "---\nsteps: many\n---\n", bad_steps },
        .{ "---\nhidden: yes\n---\n", bad_hidden },
    }) |c| {
        errdefer std.debug.print("{s}\n", .{c[0]});
        try std.testing.expectEqualStrings(c[1], (try parse(a, c[0], "x", "x.md")).bad);
    }
}

test "fuzz: agent_frontmatter" {
    try std.testing.fuzz({}, struct {
        fn one(_: void, smith: *std.testing.Smith) !void {
            var buf: [4096]u8 = undefined;
            const bytes = buf[0..smith.slice(&buf)];
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            const d = switch (try parse(a, bytes, "fuzz", ".cx/agents/fuzz.md")) {
                .ok => |d| d,
                .bad => |why| return std.testing.expect(why.len > 0),
            };
            if (d.tools) |t| for (t) |name| try std.testing.expect(name.len > 0);
            switch (try defs.build(a, d, null)) {
                .bad => |why| try std.testing.expect(why.len > 0),
                .ok => |r| {
                    try std.testing.expect(defs.validName(r.agent.name));
                    try std.testing.expect(r.agent.mode != .internal);
                    try std.testing.expect(r.agent.tools.entries.len <= defs.max_tools);
                    try std.testing.expect(r.agent.rules.len <= defs.max_rules);
                    for (r.agent.rules) |rule| try std.testing.expect(rule.action != .allow);
                    try std.testing.expect(r.agent.prompt.len <= defs.max_prompt_bytes);
                    try std.testing.expect(std.mem.indexOfAny(u8, r.agent.description, "\n\r\t") == null);
                },
            }
        }
    }.one, .{ .corpus = &.{@import("fuzz_seed").slice("---\nname: rev\ndescription: Reviews\ntools: [Read, 'Task(explore, general)', mcp__gh__*]\npermissions: [{\"tool\":\"shell\",\"action\":\"ask\"}]\nsteps: 3\n---\nBody.\n")} });
}
