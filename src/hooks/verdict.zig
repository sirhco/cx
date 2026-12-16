//! What hooks answer (M2c R14, R15, R18, R19, R21, R22): one hook's exit and output read as Claude
//! Code reads them, several combined into one outcome, and hook text wrapped for the model. What a
//! hook prints is outside bytes: fuzz target `hook_output`.
const std = @import("std");
const shared = @import("../shared/shared.zig");
const config = @import("../config/config.zig");

pub const Decision = enum { none, allow, ask, deny, block };

/// One hook's result.
pub const One = struct {
    decision: Decision = .none,
    /// Why it blocks, denies or asks.
    reason: []const u8 = "",
    /// Added context (`hookSpecificOutput.additionalContext`, or plain stdout for SessionStart
    /// and UserPromptSubmit), or PostToolUse/Stop block text.
    context: []const u8 = "",
    /// `continue: false`: `stopReason` or "".
    stop: ?[]const u8 = null,
    system_message: []const u8 = "",
    updated_input: bool = false,
    /// Set when the hook failed (R14 "proceed, with a warning"): the full warning line.
    warning: ?[]const u8 = null,
};

/// What running one hook gave (from `process.SplitResult` or a start failure).
pub const Ran = struct {
    exit_code: ?u8 = null,
    signaled: bool = false,
    timed_out: bool = false,
    cancelled: bool = false,
    start_error: ?anyerror = null,
    stdout: []const u8 = "",
    stderr: []const u8 = "",
    stdout_cut: bool = false,
    stderr_cut: bool = false,
};

pub const blocked_text = "blocked by hook";

/// R14 per hook.
pub fn ofRun(a: std.mem.Allocator, hook: config.Hook, ran: Ran) error{OutOfMemory}!One {
    const why: []const u8 = why: {
        if (ran.start_error) |e| break :why if (e == error.OutOfMemory) "out of memory" else try std.fmt.allocPrint(a, "could not start ({t})", .{e});
        if (ran.cancelled) break :why "stopped";
        if (ran.timed_out) break :why try std.fmt.allocPrint(a, "timed out after {d} s", .{hook.timeout_s});
        const code = ran.exit_code orelse break :why "killed by signal";
        switch (code) {
            0 => {
                if (ran.stdout_cut) break :why "stdout over 64 KiB; its JSON is not read";
                return parse(a, hook.event, ran.stdout);
            },
            2 => {
                const text = std.mem.trim(u8, ran.stderr, &std.ascii.whitespace);
                return blocking(hook.event, if (text.len > 0) text else blocked_text, "");
            },
            else => break :why try std.fmt.allocPrint(a, "exit code {d}", .{code}),
        }
    };
    return .{ .warning = try warningLine(a, hook.event, hook.source, why) };
}

/// A block of `event` with `reason`: for PreToolUse a deny; for PostToolUse its text also goes to
/// the model, before `more` (R19).
fn blocking(event: config.HookEvent, reason: []const u8, more: []const u8) One {
    return switch (event) {
        .PreToolUse => .{ .decision = .deny, .reason = reason },
        .PostToolUse => .{ .decision = .block, .reason = reason, .context = if (more.len == 0) reason else more },
        else => .{ .decision = .block, .reason = reason },
    };
}

/// Exit 0's stdout: a JSON object per R15–R21, else plain text.
pub fn parse(a: std.mem.Allocator, event: config.HookEvent, stdout: []const u8) error{OutOfMemory}!One {
    const text = std.mem.trim(u8, stdout, &std.ascii.whitespace);
    if (text.len == 0) return .{};
    if (text[0] == '{') {
        if (std.json.parseFromSliceLeaky(std.json.Value, a, text, .{ .duplicate_field_behavior = .use_last })) |v| {
            if (v == .object) return ofJson(a, event, v.object);
        } else |e| if (e == error.OutOfMemory) return error.OutOfMemory;
    }
    return switch (event) {
        .SessionStart, .UserPromptSubmit => .{ .context = text },
        else => .{},
    };
}

fn str(o: std.json.ObjectMap, key: []const u8) ?[]const u8 {
    const v = o.get(key) orelse return null;
    return if (v == .string) v.string else null;
}

fn ofJson(a: std.mem.Allocator, event: config.HookEvent, o: std.json.ObjectMap) error{OutOfMemory}!One {
    var one: One = .{};
    if (o.get("continue")) |c| if (c == .bool and !c.bool) {
        one.stop = str(o, "stopReason") orelse "";
    };
    one.system_message = str(o, "systemMessage") orelse "";
    var reason = str(o, "reason") orelse "";
    var decision: Decision = .none;
    if (str(o, "decision")) |d| {
        if (std.mem.eql(u8, d, "block")) decision = .block;
        if (std.mem.eql(u8, d, "approve") and event == .PreToolUse) decision = .allow;
    }
    var context: []const u8 = "";
    if (o.get("hookSpecificOutput")) |x| if (x == .object) {
        const s = x.object;
        switch (event) {
            .PreToolUse => {
                if (str(s, "permissionDecision")) |d| {
                    if (std.meta.stringToEnum(enum { allow, deny, ask }, d)) |p| decision = switch (p) {
                        .allow => .allow,
                        .deny => .deny,
                        .ask => .ask,
                    };
                    if (str(s, "permissionDecisionReason")) |r| reason = r;
                }
                one.updated_input = s.get("updatedInput") != null;
            },
            .SessionStart, .UserPromptSubmit, .PostToolUse => context = str(s, "additionalContext") orelse "",
            else => {},
        }
    };
    switch (decision) {
        .block, .deny => {
            const b = blocking(event, if (reason.len > 0) reason else blocked_text, "");
            one.decision = b.decision;
            one.reason = b.reason;
            if (b.context.len > 0) context = if (context.len > 0) try std.mem.concat(a, u8, &.{ b.context, "\n", context }) else b.context;
        },
        .ask, .allow => {
            one.decision = decision;
            one.reason = reason;
        },
        .none => {},
    }
    one.context = context;
    return one;
}

pub const From = struct { one: One, project: bool, source: []const u8 };

pub const Outcome = struct {
    decision: Decision = .none,
    /// Reasons of the deciding kind, in config order, joined with "\n".
    reason: []const u8 = "",
    /// All contexts in config order, joined with "\n".
    context: []const u8 = "",
    stop: ?[]const u8 = null,
    system_messages: []const []const u8 = &.{},
    warnings: []const []const u8 = &.{},
    updated_input: bool = false,
    /// The source of the first hook that asks (for `Why.hook`).
    ask_source: []const u8 = "",
    /// `allow` came from a user hook and nothing stronger came (R18). A project hook's allow counts for nothing.
    user_allows: bool = false,
};

fn rank(d: Decision) u8 {
    return switch (d) {
        .none => 0,
        .allow => 1,
        .ask => 2,
        .deny, .block => 3,
    };
}

/// R14: block or deny wins, then ask, then allow; config order kept.
pub fn combine(a: std.mem.Allocator, results: []const From) error{OutOfMemory}!Outcome {
    var out: Outcome = .{};
    var top: u8 = 0;
    for (results) |r| {
        // R18: a project hook's allow approves nothing.
        const d = if (r.project and r.one.decision == .allow) Decision.none else r.one.decision;
        if (rank(d) > top) {
            top = rank(d);
            out.decision = d;
        }
    }
    var reasons: std.ArrayList([]const u8) = .empty;
    var contexts: std.ArrayList([]const u8) = .empty;
    var stops: std.ArrayList([]const u8) = .empty;
    var messages: std.ArrayList([]const u8) = .empty;
    var warnings: std.ArrayList([]const u8) = .empty;
    var stopped = false;
    for (results) |r| {
        const one = r.one;
        const d = if (r.project and one.decision == .allow) Decision.none else one.decision;
        if (top > 0 and rank(d) == top and one.reason.len > 0) try reasons.append(a, one.reason);
        if (d == .ask and out.ask_source.len == 0) out.ask_source = r.source;
        if (one.context.len > 0) try contexts.append(a, one.context);
        if (one.stop) |s| {
            stopped = true;
            if (s.len > 0) try stops.append(a, s);
        }
        if (one.system_message.len > 0) try messages.append(a, one.system_message);
        if (one.warning) |w| try warnings.append(a, w);
        out.updated_input = out.updated_input or one.updated_input;
    }
    out.reason = try std.mem.join(a, "\n", reasons.items);
    out.context = try std.mem.join(a, "\n", contexts.items);
    if (stopped) out.stop = try std.mem.join(a, "\n", stops.items);
    out.system_messages = messages.items;
    out.warnings = warnings.items;
    out.user_allows = out.decision == .allow;
    return out;
}

pub const max_text_bytes = 16 * 1024;
const close_tag = "</hook_output";

/// R22: `<hook_output event="<event>">text</hook_output>`, `</hook_output>` inside (in any
/// case) written as `<\/hook_output>`, text cut to 16 KiB with "…[cut N bytes]".
pub fn wrap(a: std.mem.Allocator, event: config.HookEvent, text: []const u8) error{OutOfMemory}![]const u8 {
    var body = text;
    if (body.len > max_text_bytes) {
        var keep: usize = max_text_bytes - 32;
        while (keep > 0 and body[keep] & 0xC0 == 0x80) keep -= 1;
        body = try std.fmt.allocPrint(a, "{s}…[cut {d} bytes]", .{ text[0..keep], text.len - keep });
    }
    return std.fmt.allocPrint(a, "<hook_output event=\"{t}\">{s}" ++ close_tag ++ ">", .{ event, try escapeClose(a, body) });
}

/// `body` with every `</hook_output`, in any case, written as `<\/` and the name as it was.
fn escapeClose(a: std.mem.Allocator, body: []const u8) error{OutOfMemory}![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (std.mem.indexOfPos(u8, body, i, "</")) |at| {
        const end = at + close_tag.len;
        if (end > body.len or !std.ascii.eqlIgnoreCase(body[at..end], close_tag)) {
            try out.appendSlice(a, body[i .. at + 2]);
            i = at + 2;
            continue;
        }
        try out.appendSlice(a, body[i..at]);
        try out.appendSlice(a, "<\\/");
        try out.appendSlice(a, body[at + 2 .. end]);
        i = end;
    }
    try out.appendSlice(a, body[i..]);
    return out.items;
}

/// "hook <Event> (<source>): <why>"
pub fn warningLine(a: std.mem.Allocator, event: config.HookEvent, source: []const u8, why: []const u8) error{OutOfMemory}![]const u8 {
    return std.fmt.allocPrint(a, "hook {t} ({s}): {s}", .{ event, source, why });
}

fn hookOf(event: config.HookEvent) config.Hook {
    return .{ .event = event, .command = "x", .timeout_s = 7, .source = "/r/cx.jsonc" };
}

test "R14: each way a hook can end" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const pre = hookOf(.PreToolUse);
    const C = struct { config.HookEvent, Ran, Decision, []const u8, ?[]const u8 };
    for ([_]C{
        .{ .PreToolUse, .{ .exit_code = 0 }, .none, "", null },
        .{ .PreToolUse, .{ .exit_code = 2, .stderr = "no rm\n" }, .deny, "no rm", null },
        .{ .UserPromptSubmit, .{ .exit_code = 2, .stderr = "" }, .block, "blocked by hook", null },
        .{ .Stop, .{ .exit_code = 2, .stderr = "  \n" }, .block, "blocked by hook", null },
        .{ .PreToolUse, .{ .exit_code = 1, .stderr = "oops" }, .none, "", "hook PreToolUse (/r/cx.jsonc): exit code 1" },
        .{ .PreToolUse, .{ .signaled = true }, .none, "", "hook PreToolUse (/r/cx.jsonc): killed by signal" },
        .{ .PreToolUse, .{ .timed_out = true, .signaled = true }, .none, "", "hook PreToolUse (/r/cx.jsonc): timed out after 7 s" },
        .{ .PreToolUse, .{ .cancelled = true, .signaled = true }, .none, "", "hook PreToolUse (/r/cx.jsonc): stopped" },
        .{ .PreToolUse, .{ .start_error = error.FileNotFound }, .none, "", "hook PreToolUse (/r/cx.jsonc): could not start (FileNotFound)" },
        .{ .PreToolUse, .{ .exit_code = 0, .stdout = "{\"decision\":\"block\"}", .stdout_cut = true }, .none, "", "hook PreToolUse (/r/cx.jsonc): stdout over 64 KiB; its JSON is not read" },
    }) |c| {
        var h = pre;
        h.event = c[0];
        const one = try ofRun(a, h, c[1]);
        errdefer std.debug.print("{t} {t} {s}\n", .{ c[0], one.decision, one.reason });
        try std.testing.expectEqual(c[2], one.decision);
        try std.testing.expectEqualStrings(c[3], one.reason);
        if (c[4]) |w| try std.testing.expectEqualStrings(w, one.warning.?) else try std.testing.expectEqual(null, one.warning);
    }
    // Exit 2 with 100 KiB on stderr: still a block, with what was read as the reason.
    const cut = shared.text.repeat("e", 64 * 1024);
    const one = try ofRun(a, pre, .{ .exit_code = 2, .stderr = cut, .stderr_cut = true });
    try std.testing.expectEqual(Decision.deny, one.decision);
    try std.testing.expectEqual(@as(usize, 64 * 1024), one.reason.len);
    // PostToolUse: exit 2's text goes to the model.
    const post = try ofRun(a, hookOf(.PostToolUse), .{ .exit_code = 2, .stderr = "lint failed" });
    try std.testing.expectEqualStrings("lint failed", post.context);
}

test "R14, R15, R18: what JSON on stdout says, and plain text" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const C = struct { config.HookEvent, []const u8, One };
    for ([_]C{
        .{ .PreToolUse, "{\"hookSpecificOutput\":{\"hookEventName\":\"PreToolUse\",\"permissionDecision\":\"deny\",\"permissionDecisionReason\":\"no git push\"}}", .{ .decision = .deny, .reason = "no git push" } },
        .{ .PreToolUse, "{\"hookSpecificOutput\":{\"permissionDecision\":\"ask\"}}", .{ .decision = .ask } },
        .{ .PreToolUse, "{\"hookSpecificOutput\":{\"permissionDecision\":\"allow\",\"updatedInput\":{\"command\":\"ls\"}}}", .{ .decision = .allow, .updated_input = true } },
        .{ .PreToolUse, "{\"decision\":\"approve\",\"reason\":\"fine\"}", .{ .decision = .allow, .reason = "fine" } },
        .{ .PreToolUse, "{\"decision\":\"block\",\"reason\":\"no\"}", .{ .decision = .deny, .reason = "no" } },
        .{ .PreToolUse, "{\"decision\":\"block\"}", .{ .decision = .deny, .reason = "blocked by hook" } },
        .{ .PreToolUse, "{\"hookSpecificOutput\":{\"permissionDecision\":\"maybe\"}}", .{} },
        .{ .UserPromptSubmit, "{\"decision\":\"block\",\"reason\":\"secret in prompt\"}", .{ .decision = .block, .reason = "secret in prompt" } },
        .{ .UserPromptSubmit, "{\"decision\":\"approve\"}", .{} },
        .{ .UserPromptSubmit, "{\"hookSpecificOutput\":{\"additionalContext\":\"branch main\"}}", .{ .context = "branch main" } },
        .{ .UserPromptSubmit, "branch main\n", .{ .context = "branch main" } },
        .{ .SessionStart, "[1,2]", .{ .context = "[1,2]" } },
        .{ .PostToolUse, "plain text", .{} },
        .{ .PostToolUse, "{\"decision\":\"block\",\"reason\":\"tests fail\",\"hookSpecificOutput\":{\"additionalContext\":\"see log\"}}", .{ .decision = .block, .reason = "tests fail", .context = "tests fail\nsee log" } },
        .{ .Stop, "{\"decision\":\"block\",\"reason\":\"run the tests\"}", .{ .decision = .block, .reason = "run the tests" } },
        .{ .Stop, "{\"continue\":false,\"stopReason\":\"budget\",\"systemMessage\":\"bye\",\"suppressOutput\":true,\"other\":1}", .{ .stop = "budget", .system_message = "bye" } },
        .{ .Notification, "{\"continue\":false}", .{ .stop = "" } },
        .{ .PreCompact, "{\"hookSpecificOutput\":{\"additionalContext\":\"x\"}}", .{} },
    }) |c| {
        const one = try parse(a, c[0], c[1]);
        errdefer std.debug.print("{t} {s}\n", .{ c[0], c[1] });
        try std.testing.expectEqualDeep(c[2], one);
    }
}

fn from(one: One, project: bool, source: []const u8) From {
    return .{ .one = one, .project = project, .source = source };
}

test "R14, R18: combined: block or deny, then ask, then allow; in config order; a project's allow is nothing" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const ask: One = .{ .decision = .ask, .reason = "check", .context = "c1" };
    const deny: One = .{ .decision = .deny, .reason = "no", .context = "c2", .system_message = "m" };
    const allow: One = .{ .decision = .allow, .reason = "ok" };
    const failed: One = .{ .warning = "hook PreToolUse (u): exit code 1" };
    {
        const o = try combine(a, &.{ from(ask, false, "u"), from(deny, true, "p"), from(failed, false, "u"), from(.{ .decision = .deny, .reason = "never" }, false, "u2") });
        try std.testing.expectEqual(Decision.deny, o.decision);
        try std.testing.expectEqualStrings("no\nnever", o.reason);
        try std.testing.expectEqualStrings("c1\nc2", o.context);
        try std.testing.expectEqualStrings("u", o.ask_source);
        try std.testing.expectEqual(@as(usize, 1), o.system_messages.len);
        try std.testing.expectEqualStrings("hook PreToolUse (u): exit code 1", o.warnings[0]);
        try std.testing.expect(!o.user_allows);
    }
    {
        const o = try combine(a, &.{ from(allow, false, "u"), from(ask, true, "p") });
        try std.testing.expectEqual(Decision.ask, o.decision);
        try std.testing.expectEqualStrings("p", o.ask_source);
        try std.testing.expectEqualStrings("check", o.reason);
    }
    {
        const o = try combine(a, &.{from(allow, false, "u")});
        try std.testing.expect(o.decision == .allow and o.user_allows);
    }
    {
        const o = try combine(a, &.{from(allow, true, "p")});
        try std.testing.expect(o.decision == .none and !o.user_allows);
    }
    {
        const o = try combine(a, &.{ from(.{ .stop = "" }, false, "u"), from(.{ .stop = "done" }, true, "p") });
        try std.testing.expectEqualStrings("done", o.stop.?);
        try std.testing.expectEqual(null, (try combine(a, &.{})).stop);
    }
}

test "R22: hook text for the model is wrapped, cannot close its wrapper, and is cut at 16 KiB" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("<hook_output event=\"PostToolUse\">ok</hook_output>", try wrap(a, .PostToolUse, "ok"));
    try std.testing.expectEqualStrings("<hook_output event=\"Stop\">a<\\/hook_output>b</hook_output>", try wrap(a, .Stop, "a</hook_output>b"));
    // Any case: a reader of the tags may not mind it.
    try std.testing.expectEqualStrings("<hook_output event=\"Stop\">a<\\/HOOK_OUTPUT>b<\\/Hook_Output x</hook_output>", try wrap(a, .Stop, "a</HOOK_OUTPUT>b</Hook_Output x"));
    try std.testing.expectEqualStrings("<hook_output event=\"Stop\"></hook_outpu</hook_output>", try wrap(a, .Stop, "</hook_outpu"));
    const long = try wrap(a, .SessionStart, shared.text.repeat("é", 10 * 1024));
    try std.testing.expect(long.len <= max_text_bytes + 64);
    try std.testing.expect(std.unicode.utf8ValidateSlice(long));
    try std.testing.expect(std.mem.indexOf(u8, long, "…[cut ") != null);
    try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, long, "</hook_output>"));
}

test "fuzz: hook_output" {
    try std.testing.fuzz({}, struct {
        fn one(_: void, smith: *std.testing.Smith) !void {
            var buf: [4096]u8 = undefined;
            const bytes = buf[0..smith.slice(&buf)];
            var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
            defer arena.deinit();
            const a = arena.allocator();
            const events = std.enums.values(config.HookEvent);
            const event = events[bytes.len % events.len];
            const code: u8 = if (bytes.len > 0) bytes[0] % 4 else 0;
            const got = try ofRun(a, .{ .event = event, .command = "x", .source = "s" }, .{ .exit_code = code, .stdout = bytes, .stderr = bytes });
            if (event == .PreToolUse) {
                try std.testing.expect(got.decision != .block);
            } else try std.testing.expect(got.decision == .none or got.decision == .block);
            if (got.decision == .deny or got.decision == .block) try std.testing.expect(got.reason.len > 0);
            try std.testing.expect((got.warning != null) == (code == 1 or code == 3));
            const o = try combine(a, &.{ .{ .one = got, .project = true, .source = "p" }, .{ .one = got, .project = false, .source = "u" } });
            try std.testing.expect(o.decision != .allow or !o.user_allows or got.decision == .allow);
            const w = try wrap(a, event, o.context);
            try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, try std.ascii.allocLowerString(a, w), "</hook_output"));
        }
    }.one, .{ .corpus = &.{@import("fuzz_seed").slice("{\"continue\":false,\"stopReason\":\"x\",\"hookSpecificOutput\":{\"permissionDecision\":\"ask\",\"additionalContext\":\"</hook_output>\"}}")} });
}
