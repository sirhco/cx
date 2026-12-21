//! The composer's `/` commands: which text is one, and what `/help`, `/cost` and the lists say.
const std = @import("std");
const shared = @import("../shared/shared.zig");
const gateway = @import("../gateway/gateway.zig");
const runtime = @import("../runtime/runtime.zig");
const session = @import("../session/session.zig");
const app_mod = @import("app.zig");
const footer = @import("footer.zig");
const keys = @import("keys.zig");
const picker = @import("picker.zig");

pub const Command = union(enum) {
    /// The model named after it; null opens the list.
    model: ?[]const u8,
    clear,
    @"resume",
    cost,
    help,
    quit,
    /// The mode named after it; null opens the list.
    mode: ?[]const u8,
    permissions,
    /// List the hooks, and change this project's trust answer (M2c R9).
    hooks,
    /// List the skills (M2c R31).
    skills,
    /// List the MCP servers (M3a R28).
    mcp,
    /// The agent named after it; null opens the list (M3b R9).
    agent: ?[]const u8,
    /// The rest of the line: what the summary should keep in view. May be empty.
    compact: []const u8,
    /// Looks like a command and is none.
    unknown,
};

pub const unknown_text = "no such command: /help lists them, and // sends a message that starts with /";

/// Null when `text` is a message.
pub fn parse(text: []const u8) ?Command {
    if (text.len == 0 or text[0] != '/' or std.mem.startsWith(u8, text, "//")) return null;
    var words = std.mem.tokenizeAny(u8, text[1..], &std.ascii.whitespace);
    const name = words.next() orelse return .unknown;
    if (std.mem.eql(u8, name, "compact")) return .{ .compact = std.mem.trim(u8, words.rest(), &std.ascii.whitespace) };
    const arg = words.next();
    if (words.next() != null) return .unknown;
    if (std.mem.eql(u8, name, "model")) return .{ .model = arg };
    if (std.mem.eql(u8, name, "mode")) return .{ .mode = arg };
    if (std.mem.eql(u8, name, "agent")) return .{ .agent = arg };
    if (arg != null) return .unknown;
    inline for (.{ "clear", "resume", "cost", "help", "quit", "permissions", "hooks", "skills", "mcp" }) |n| if (std.mem.eql(u8, name, n)) return @field(Command, n);
    return .unknown;
}

/// What is sent for a message: `//` at its start stands for `/`.
pub fn message(text: []const u8) []const u8 {
    return if (std.mem.startsWith(u8, text, "//")) text[1..] else text;
}

pub const help_text =
    \\/model [provider/model]  choose the model for the next turns
    \\/mode [mode]             choose what runs without asking: ask, accept-edits, auto, full-access
    \\/agent [name]            choose the agent for the next turns
    \\/permissions             show rules and remembered approvals, and remove an approval
    \\/hooks                   list hooks, and trust or distrust this project's hooks
    \\/skills                  list skills; /<skill> [text] sends one with your text
    \\/mcp                     list MCP servers, reconnect one, and trust or distrust this project
    \\/compact [focus]         summarise older messages to free context; focus says what to keep
    \\/clear                   start a new session
    \\/resume                  go on with another session of this project
    \\/cost                    tokens and estimated cost of this session
    \\/help                    this list
    \\/quit                    leave cx
    \\
    \\Enter sends. Alt-Enter, Shift-Enter or Ctrl-J starts a new line.
    \\@ completes the names of project files.
    \\Up and Down at the first and last line bring back earlier messages.
    \\Shift-Tab goes to the next mode.
    \\Esc, Ctrl-C: stop the turn. Esc closes a list. Ctrl-C clears text; twice quits.
    \\Ctrl-D quits when there is no text and no turn runs.
    \\Ctrl-O prints the whole output of the last tool, or all of a permission prompt.
;

/// Tokens and cost per model and in total.
pub fn costText(arena: std.mem.Allocator, ledger: ?*const runtime.Ledger) ![]const u8 {
    const l = ledger orelse return "no tokens used yet";
    if (l.rows.items.len == 0) return "no tokens used yet";
    var out: std.ArrayList(u8) = .empty;
    for (l.rows.items) |r| try costLine(arena, &out, r.model, r);
    if (l.rows.items.len > 1) try costLine(arena, &out, "total", l.total().row);
    try out.print(arena, "Costs are estimates from the list prices of {s}.", .{gateway.prices.as_of});
    return out.items;
}

fn costLine(arena: std.mem.Allocator, out: *std.ArrayList(u8), name: []const u8, r: runtime.Ledger.Row) !void {
    const u = r.usage;
    try out.print(arena, "{s}: {s} in", .{ try picker.oneLine(arena, name), try footer.tokens(arena, u.input_tokens) });
    if (u.cache_read_tokens > 0 or u.cache_write_tokens > 0)
        try out.print(arena, " ({s} from the cache, {s} written to it)", .{ try footer.tokens(arena, u.cache_read_tokens), try footer.tokens(arena, u.cache_write_tokens) });
    try out.print(arena, ", {s} out, ", .{try footer.tokens(arena, u.output_tokens)});
    if (r.cost == 0 and r.unpriced) try out.appendSlice(arena, "no price\n") else try out.print(arena, "{s}{s}\n", .{ try footer.money(arena, r.cost), if (r.unpriced) " and a part without a price" else "" });
}

/// ML R6: what `/model` says when it would list nothing.
pub const no_models_text = "no models: sign in with cx auth login <provider>, or list models under provider.<id>.models; /model provider/model takes any model";

/// ML R4: `current` first (unless null or empty), then `catalog` (`App.catalog`) without it.
/// The detail is the context window for a model of the built-in table, `from config` for one
/// that only config can have put in `catalog`, and none for a current model in neither. ML R10:
/// for a model in `fetched` (Copilot's own list, `App.copilot`), Copilot's context window, else
/// the table's, else `from Copilot`. With a null `catalog` (an `App` that never loaded, in
/// tests) every model of the table.
pub fn modelItems(arena: std.mem.Allocator, current: ?[]const u8, catalog: ?[]const []const u8, fetched: []const gateway.copilot_models.Entry) ![]const picker.Item {
    const cat = catalog orelse {
        const out = try arena.alloc(picker.Item, gateway.models.table.len);
        for (gateway.models.table, out) |m, *o| o.* = .{
            .label = try std.fmt.allocPrint(arena, "{s}/{s}", .{ m.provider, m.id }),
            .detail = try contextDetail(arena, m),
        };
        return out;
    };
    const c = current orelse "";
    const refs = if (c.len > 0) try runtime.model_list.withCurrent(arena, c, cat) else cat;
    const out = try arena.alloc(picker.Item, refs.len);
    for (refs, out) |ref, *o| o.* = .{ .label = ref, .detail = try detailOf(arena, ref, cat, fetched) };
    return out;
}

fn contextDetail(arena: std.mem.Allocator, m: gateway.models.Model) ![]const u8 {
    return std.fmt.allocPrint(arena, "{s} context", .{try footer.tokens(arena, m.context_window)});
}

/// ML R4: the row of the built-in table that `ref` names exactly.
fn tableModel(ref: []const u8) ?gateway.models.Model {
    for (gateway.models.table) |m| {
        if (ref.len != m.provider.len + 1 + m.id.len) continue;
        if (std.mem.startsWith(u8, ref, m.provider) and ref[m.provider.len] == '/' and std.mem.endsWith(u8, ref, m.id)) return m;
    }
    return null;
}

/// ML R4, R10: `"<n> context"`, `from config`, `from Copilot`, or empty. A fetched entry wins
/// over config.
fn detailOf(arena: std.mem.Allocator, ref: []const u8, cat: []const []const u8, fetched: []const gateway.copilot_models.Entry) ![]const u8 {
    if (fetchedEntry(ref, fetched)) |e| {
        if (e.context_window) |n| return std.fmt.allocPrint(arena, "{s} context", .{try footer.tokens(arena, n)});
        if (tableModel(ref)) |m| return contextDetail(arena, m);
        return "from Copilot";
    }
    if (tableModel(ref)) |m| return contextDetail(arena, m);
    for (cat) |x| if (std.mem.eql(u8, x, ref)) return "from config";
    return "";
}

/// ML R10: the entry of Copilot's list that `ref` (`copilot/<id>`) names.
fn fetchedEntry(ref: []const u8, fetched: []const gateway.copilot_models.Entry) ?gateway.copilot_models.Entry {
    const prefix = "copilot/";
    if (!std.mem.startsWith(u8, ref, prefix)) return null;
    for (fetched) |e| if (std.mem.eql(u8, e.id, ref[prefix.len..])) return e;
    return null;
}

/// `now_ms` is wall clock time, as in the summaries.
pub fn sessionItems(arena: std.mem.Allocator, list: []const session.Summary, now_ms: i64) ![]const picker.Item {
    const out = try arena.alloc(picker.Item, list.len);
    for (list, out) |s, *o| {
        const title = try picker.oneLine(arena, s.title);
        // The time is from a file, so it can be any number.
        o.* = .{ .label = if (shared.chat.isBlank(title)) "(no title)" else title, .detail = try age(arena, now_ms -| s.updated_ms) };
    }
    return out;
}

fn age(arena: std.mem.Allocator, ms: i64) ![]const u8 {
    const minutes: u64 = @intCast(@divFloor(@max(ms, 0), 60_000));
    if (minutes < 1) return "just now";
    if (minutes < 60) return std.fmt.allocPrint(arena, "{d} min ago", .{minutes});
    if (minutes < 24 * 60) return std.fmt.allocPrint(arena, "{d} h ago", .{minutes / 60});
    const days = minutes / (24 * 60);
    return std.fmt.allocPrint(arena, "{d} day{s} ago", .{ days, if (days == 1) "" else "s" });
}

test "R27: commands, messages, and words that are no command" {
    for ([_][]const u8{ "hello", "//x", "a /clear", " /clear", "" }) |t| try std.testing.expectEqual(null, parse(t));
    for ([_][]const u8{ "/", "/nope", "/clear now", "/model a b", "/usr/bin/x" }) |t| try std.testing.expect(parse(t).? == .unknown);
    try std.testing.expect(parse("/clear\n").? == .clear);
    try std.testing.expect(parse("/resume").? == .@"resume");
    try std.testing.expectEqual(null, parse("/model").?.model);
    try std.testing.expectEqualStrings("a/b", parse("/model a/b ").?.model.?);
    try std.testing.expectEqual(null, parse("/agent").?.agent);
    try std.testing.expectEqualStrings("plan", parse("/agent plan").?.agent.?);
    try std.testing.expect(parse("/agent a b").? == .unknown);
    try std.testing.expectEqualStrings("/x", message("//x"));
    for (std.meta.fieldNames(Command)) |n| if (!std.mem.eql(u8, n, "unknown")) try std.testing.expect(std.mem.indexOf(u8, help_text, n) != null);
}

test "R27: /cost per model and in total; ages of sessions" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    var l = runtime.Ledger.init(std.testing.allocator);
    defer l.deinit();
    try std.testing.expectEqualStrings("no tokens used yet", try costText(a, &l));
    try l.add("fake/m", .{ .input_tokens = 1500, .output_tokens = 20 }, 1);
    try l.add("anthropic/claude-sonnet-5-5", .{ .input_tokens = 1_000_000, .cache_read_tokens = 500_000 }, 1);
    const t = try costText(a, &l);
    try std.testing.expect(std.mem.startsWith(u8, t, "fake/m: 1.5k in, 20 out, no price\nanthropic/claude-sonnet-5-5: 1.0M in (500.0k from the cache, 0 written to it), 0 out, $"));
    try std.testing.expect(std.mem.indexOf(u8, t, "\ntotal: 1.0M in") != null);
    try std.testing.expect(std.mem.indexOf(u8, t, " and a part without a price\n") != null);
    for ([_]i64{ -5, 61_000, 7_300_000, 90_000_000, 200_000_000 }, [_][]const u8{ "just now", "1 min ago", "2 h ago", "1 day ago", "2 days ago" }) |ms, want| try std.testing.expectEqualStrings(want, try age(a, ms));
    // An `App` that never loaded has no list: every model of the table (ML R4).
    try std.testing.expect((try modelItems(a, null, null, &.{})).len == gateway.models.table.len);
}

// What the app does with them.

const Harness = @import("test_ui.zig").Harness;
const TestUi = @import("test_ui.zig").TestUi;
const untilInput = @import("test_ui.zig").untilInput;
const expect = std.testing.expect;

fn ready() !Harness {
    var h = Harness.init();
    errdefer h.deinit();
    try h.app.loaded("fake/m", h.now);
    return h;
}

/// What `App.resumed` and `App.sessionOpened` use of a conversation.
fn earlier(h: *Harness, model: []const u8, prompts: []const []const u8) !runtime.Conversation {
    var conv: runtime.Conversation = undefined;
    conv.ledger = .init(std.testing.allocator);
    conv.recorded_model = model;
    conv.history = .empty;
    for (prompts) |p| try conv.history.append(h.arena.allocator(), .{ .role = .user, .text = p });
    return conv;
}

fn draft(h: *const Harness) []const u8 {
    return h.app.editor.text.items;
}

fn printed(h: *Harness, text: []const u8) !void {
    _ = try h.screen();
    if (std.mem.indexOf(u8, h.transcript.items, text) != null) return;
    std.debug.print("not in the transcript: {s}\n{s}", .{ text, h.transcript.items });
    return error.NotPrinted;
}

test "R27: commands act, refuse while a turn runs, and are never sent" {
    var h = Harness.init();
    defer h.deinit();
    for ([_][]const u8{ "/clear", "/resume", "/model", "/model x/y" }) |c| { // there is no model yet
        try h.typed(c);
        try h.typed("\r");
        try h.has("cx is still loading");
        try h.typed("\x1b");
        try h.typed("\x03");
        try std.testing.expectEqual(null, h.action());
        try std.testing.expectEqual(null, h.app.model);
    }
    try h.app.loaded("fake/m", h.now);
    try h.typed("/nope\r");
    try h.has("no such command");
    try h.has("> /nope");
    try h.typed("\x03/clear\r");
    try expect(h.action().? == .clear);
    try h.typed("/resume\r");
    try expect(h.action().? == .list_sessions);
    try h.typed("/model nope\r");
    try h.has("a model is named provider/model");
    try h.typed("\x03/model x/y\r");
    try h.has("x/y · ask");
    try h.typed("/model\r");
    try h.has("Model  type to filter");
    try h.typed("opus-5-5");
    try h.has("❯ ");
    try h.typed("\r");
    try expect(std.mem.indexOf(u8, h.app.model.?, "opus-5-5") != null);
    try h.typed("/cost\r");
    try h.typed("/help\r");
    try printed(&h, "no tokens used yet\n");
    try printed(&h, "Ctrl-D quits");
    try h.typed("//x\r");
    try h.sent("/x");
    for ([_][]const u8{ "/model\r", "/model x/y\r", "/clear\r", "/resume\r" }) |c| {
        h.app.notice = null;
        try h.typed(c);
        try h.has("not while a turn runs");
        try std.testing.expectEqual(null, h.action());
        h.app.editor.clear();
    }
    try h.typed("\x03"); // stops the turn
    try expect(h.action().? == .cancel);
    try h.app.turnEnded(.{ .status = .cancelled }, h.now);
    // A queued message comes back as it was typed, not as a command.
    try h.typed("go\r//quit\r");
    try h.sent("go");
    try h.has("queued: //quit");
    try h.typed("\x1b");
    try expect(h.action().? == .cancel);
    try h.app.turnEnded(.{ .status = .cancelled }, h.now);
    try h.has("> //quit");
    try h.typed("\x03/quit\r");
    try expect(h.action().? == .quit);
    try std.testing.expectEqual(null, h.action());
}

const two_sessions = [_]session.Summary{ .{ .id = "aa", .title = "first", .updated_ms = 0 }, .{ .id = "bb", .title = "", .updated_ms = 60_000 } };

test "R27, R11: the list of sessions; Esc and Ctrl-C only close it" {
    var h = try ready();
    defer h.deinit();
    try h.app.chooseSession(&.{}, 0, h.now);
    try h.has("no other session");
    for ([_][]const u8{ "\x1b", "\x03" }) |close| {
        try h.typed("draft");
        try h.app.chooseSession(&two_sessions, 120_000, h.now);
        try h.has("❯ first  2 min ago\n  (no title)  1 min ago\n");
        try h.typed("\x04\x0f"); // neither quits nor prints
        try h.typed(close);
        try h.has("> draft\n");
        try std.testing.expectEqual(null, h.action());
        try h.typed("\x03");
        try h.has("> \n");
    }
    try h.typed("/resume\rhi\r"); // in one read
    try expect(h.action().? == .list_sessions);
    try h.sent("hi");
    try h.app.chooseSession(&two_sessions, 120_000, h.now);
    try std.testing.expectEqual(null, h.app.list);
    try h.app.turnEnded(.{ .status = .done }, h.now);
    try h.typed("/resume\r/model\r"); // one list at a time
    try expect(h.action().? == .list_sessions);
    try h.app.chooseSession(&two_sessions, 120_000, h.now);
    try h.typed("\x1b[B");
    _ = try h.screen();
    try h.typed("\r");
    const a = h.action().?.open_session;
    defer std.testing.allocator.free(a);
    try std.testing.expectEqualStrings("bb", a);
    try std.testing.expectEqual(null, h.app.list);
}

test "R25, R27: a paste at an open list chooses nothing and goes to the draft" {
    var h = try ready();
    defer h.deinit();
    for (0..2) |i| {
        if (i == 0) try h.typed("/model\r") else try h.app.chooseSession(&two_sessions, 0, h.now);
        h.now += 10_000;
        try h.typed("\x1b[200~one\rtwo\r\x1b[201~");
        try std.testing.expectEqual(h.now, h.app.text_at);
        try h.has("the paste went to your draft");
        try h.has("type to filter\n❯ ");
        try std.testing.expectEqual(null, h.action());
        h.now += 10_000;
        try h.typed("f");
        try std.testing.expectEqual(h.now, h.app.text_at);
        try h.typed("\x1b");
        try std.testing.expectEqualStrings("fake/m", h.app.model.?);
        try h.has("> one\n  two\n");
        try h.typed("\x03");
    }
}

test "R27: the chosen row stays on the screen in any window, and a prompt comes before a list" {
    var h = try ready();
    defer h.deinit();
    try h.typed("/model\r");
    for (0..gateway.models.table.len - 1) |_| try h.typed("\x1b[B");
    const last = gateway.models.table[gateway.models.table.len - 1];
    const want = try std.fmt.allocPrint(h.arena.allocator(), "❯ {s}/", .{last.provider});
    for ([_]@import("tty.zig").Size{ .{ .cols = 60, .rows = 20 }, .{ .cols = 30, .rows = 6 }, .{ .cols = 200, .rows = 60 } }) |size| for ([_]bool{ false, true }) |notice| {
        h.app.resized(size);
        h.app.notice = if (notice) .{ .text = "something", .until = h.now + 1 } else null;
        try h.has(want);
        if (notice) try h.has("something\n");
    };
    // As with the lists of `/mode` and `/permissions` while a turn runs.
    h.app.phase = .running;
    try h.event(.{ .permission = .{ .seq = 1, .call = .{ .id = "1", .name = "shell", .args_json = "{\"command\":\"ls\"}" }, .preview = null } });
    try h.has("Allow shell?\n  ls\ny once");
    h.now += 2000;
    try h.typed("y");
    try expect(h.action().?.answer.answer == .allow);
}

test "R8, R27: titles and model names from outside steer no terminal and add no lines" {
    const evil = "x\x1b]0;t\x07\x1b[31mred\nab\tc\u{202e}\u{9b}2J";
    const shown = "xred ab c";
    var h = try ready();
    defer h.deinit();
    const list = [_]session.Summary{
        .{ .id = "aa", .title = evil, .updated_ms = std.math.minInt(i64) },
        .{ .id = "bb", .title = "\x1b[2J\n", .updated_ms = std.math.maxInt(i64) },
    };
    try h.app.chooseSession(&list, 0, h.now);
    try h.has("❯ " ++ shown ++ "  ");
    try h.has("\n  (no title)  just now\n");
    try h.typed("\x1b");
    // Pasted and typed after `/model`.
    try h.typed("\x1b[200~/model p/a\x1b[31mb\u{202e}\x1b[201~c\u{202e}d\r");
    try std.testing.expectEqualStrings("p/abcd", h.app.model.?);
    try printed(&h, "model: p/abcd\n");
    try h.typed("\x1b[200~/model p/a\nb\x1b[201~\r");
    try h.has("no such command");
    try h.typed("\x03");
    // Recorded in a session, and in its usage.
    var conv = try earlier(&h, "p/" ++ evil, &.{"hi"});
    defer conv.ledger.deinit();
    try h.app.sessionOpened(&conv);
    try conv.ledger.add("p/" ++ evil, .{ .input_tokens = 7 }, 7);
    try h.has("\np/" ++ shown ++ " · ask · ");
    try h.typed("/cost\r");
    try printed(&h, "\np/" ++ shown ++ ": 7 in, 0 out, no price\nCosts ");
    for ([_][]const u8{ h.transcript.items, try h.screen() }) |all| for ([_][]const u8{ "\x1b", "\x07", "\u{9b}", "\u{202e}" }) |bad| {
        try expect(std.mem.indexOf(u8, all, bad) == null);
    };
}

test "R24, R27: no draft is lost with /clear and /resume" {
    const up = "\x1b[A";
    for ([_]bool{ false, true }) |other| for ([_]enum { over, recalled, behind }{ .over, .recalled, .behind }) |case| {
        var h = try ready();
        defer h.deinit();
        try h.typed("sent\r");
        try h.sent("sent");
        try h.app.turnEnded(.{ .status = .done }, h.now);
        const command = if (other) "/resume" else "/clear";
        switch (case) {
            // The command is typed over a recalled prompt.
            .over => {
                try h.typed("my draft" ++ up ++ "\x15");
                try h.typed(command);
                try h.typed("\r");
            },
            // It is in the history itself.
            .recalled => {
                try h.app.editor.remember(command);
                try h.typed("my draft" ++ up);
                try std.testing.expectEqualStrings(command, draft(&h));
                try h.typed("\r");
            },
            // The draft came right behind it, and an old prompt is shown instead.
            .behind => {
                try h.typed(command);
                try h.typed("\rmy draft" ++ up);
            },
        }
        var old: [300][]const u8 = undefined; // more than the history holds
        for (&old, 0..) |*o, i| o.* = try std.fmt.allocPrint(h.arena.allocator(), "old {d}", .{i});
        var conv = try earlier(&h, "", &old);
        defer conv.ledger.deinit();
        if (other) {
            try expect(h.action().? == .list_sessions);
            try h.app.chooseSession(&two_sessions, 0, h.now);
            _ = try h.screen();
            try h.typed("\r");
            const id = h.action().?.open_session;
            std.testing.allocator.free(id);
            try h.app.sessionClosed(0);
            try h.app.sessionOpened(&conv);
        } else {
            try expect(h.action().? == .clear);
            try h.app.sessionClosed(0);
        }
        try std.testing.expectEqualStrings(if (case == .behind) "sent" else "", draft(&h));
        try h.typed("\x03" ++ up);
        try std.testing.expectEqualStrings("my draft", draft(&h));
        // What was sent belongs to the other session.
        try h.typed(up);
        try std.testing.expectEqualStrings(if (other) "old 299" else "my draft", draft(&h));
    };
}

test "R20, R27: an output asked for right behind /clear is not looked for in the new session" {
    var h = try ready();
    defer h.deinit();
    try h.event(.{ .tool_end = .{ .id = "1", .handle = "b0123456789abcdef", .card = .{ .name = "shell", .arg = "ls", .status = .ok, .elapsed_ms = 1, .content = "cut" } } });
    _ = try h.screen();
    try h.typed("/clear\r\x0f/clear\r");
    try expect(h.action().? == .clear);
    try h.app.sessionClosed(2);
    try printed(&h, "2 background jobs stopped\n");
    try expect(h.action().? == .clear);
    try std.testing.expectEqual(null, h.action());
    try h.typed("\x0f");
    try h.has("no tool has run yet");
}

test "R26: a key typed before new files were seen chooses none of them" {
    const tab_and_enter = [_][]const u8{ "\t", "\r" };
    for (tab_and_enter) |key| {
        // The list has opened by itself: the key means what it meant on the screen.
        var h = try ready();
        defer h.deinit();
        try h.typed("see @ma");
        _ = try h.screen();
        h.app.setFiles(&.{"src/main.zig"});
        try h.typed(key);
        if (key[0] == '\r') {
            try h.sent("see @ma");
            continue;
        }
        try std.testing.expectEqualStrings("see @ma", draft(&h));
        try h.has("❯ src/main.zig");
        try h.typed(key);
        try std.testing.expectEqualStrings("see src/main.zig ", draft(&h));
    }
    for (tab_and_enter) |key| for ([_][]const []const u8{ &.{ "maa", "mab" }, &.{"x"} }) |files| {
        // The chosen one has gone: nothing is chosen or sent instead.
        var h = try ready();
        defer h.deinit();
        h.app.setFiles(&.{ "src/main.zig", "maa" });
        try h.typed("see @ma\x1b[B");
        try std.testing.expectEqual(@as(usize, 1), h.app.complete.selected);
        h.app.setFiles(&.{ "maa", "src/main.zig" }); // it only has another place
        try h.typed("\x1b[A\x1b[B");
        _ = try h.screen();
        const chosen = h.app.complete.files.?[h.app.complete.matches[h.app.complete.selected]];
        var left: std.ArrayList([]const u8) = .empty;
        for (files) |f| if (!std.mem.eql(u8, f, chosen)) try left.append(h.arena.allocator(), f);
        h.app.setFiles(left.items);
        try h.typed(key);
        try std.testing.expectEqualStrings("see @ma", draft(&h));
        try std.testing.expectEqual(null, h.action());
    };
}

test "out of memory at any point of a command frees everything once" {
    const run = struct {
        fn run(gpa: std.mem.Allocator) !void {
            var app: app_mod.App = .init(gpa, .{ .cols = 60, .rows = 20 });
            defer app.deinit();
            const typed = struct {
                fn typed(a: *app_mod.App, text: []const u8) !void {
                    var d: keys.Decoder = .{};
                    var left = text;
                    while (d.next(&left)) |ev| try a.input(ev, 0);
                }
            }.typed;
            try app.loaded("fake/m", 0);
            try app.editor.remember("one");
            try typed(&app, "draft\x1b[A\x15/model x/y\r/cost\r/help\r/model\rfake\x7f\x7f\x7f\x7f\r");
            try app.chooseSession(&two_sessions, 0, 0);
            try app.chooseSession(&two_sessions, 0, 0);
            var frames = std.heap.ArenaAllocator.init(gpa);
            defer frames.deinit();
            _ = try app.frame(frames.allocator(), 0);
            try typed(&app, "\x1b[200~paste\x1b[201~\r/clear\r/resume\r");
            app.setFiles(&.{"a"});
            try app.sessionClosed(1);
            var prompts = [_]shared.chat.Message{.{ .role = .user, .text = "/old" }};
            var conv: runtime.Conversation = undefined;
            conv.ledger = .init(gpa);
            conv.recorded_model = "a/b";
            conv.history = .fromOwnedSlice(&prompts);
            try app.sessionOpened(&conv);
        }
    }.run;
    try std.testing.checkAllAllocationFailures(std.testing.allocator, run, .{});
}

/// Gives `ui` a session with everything that belongs to one: a job, a file that was read, a
/// prompt and a cost.
fn openWithJob(t: *TestUi) !void {
    const io = std.testing.io;
    const rt = t.ui.rt.?;
    var diag: runtime.conversation.Diag = .{};
    t.ui.conv = try runtime.Conversation.start(&rt.store, rt.root, .{ .new = "fake/m" }, &diag);
    t.ui.app.ledger = &t.ui.conv.?.ledger;
    try t.ui.app.editor.remember("mine");
    try t.tmp.dir.writeFile(io, .{ .sub_path = "repo/read.txt", .data = "x" });
    try rt.tool_state.reads.record(io, try readPath(t), "x");
    _ = try rt.tool_state.shells.startInSession(io, &t.env, rt.root, &.{ "/bin/sleep", "60" }, t.ui.conv.?.sess.dir_path);
}

fn readPath(t: *TestUi) ![]const u8 {
    return std.fs.path.join(t.arena.allocator(), &.{ t.ui.rt.?.root, "read.txt" });
}

fn see(t: *TestUi, text: []const u8) !void {
    try t.ui.paint();
    const out = try t.written();
    if (std.mem.indexOf(u8, out, text) != null) return;
    std.debug.print("not written: {s}\n{s}\n", .{ text, out });
    return error.NotWritten;
}

test "R27, R29: a session that cannot be opened changes nothing of the open one" {
    const io = std.testing.io;
    const t = try TestUi.init("");
    defer t.deinit();
    const ui = &t.ui;
    const rt = ui.rt.?;
    try openWithJob(t);
    const mine = ui.conv.?;
    var diag: runtime.conversation.Diag = .{};
    const other = try runtime.Conversation.start(&rt.store, rt.root, .{ .new = "fake/other" }, &diag);
    const id = try t.arena.allocator().dupe(u8, other.sess.id);
    const dir = try t.arena.allocator().dupe(u8, other.sess.dir_path);
    try other.sess.append(.{ .message = .{ .role = .user, .text = "theirs" } });
    const log = try std.fs.path.join(t.arena.allocator(), &.{ dir, "log.jsonl" });
    const aside = try std.fs.path.join(t.arena.allocator(), &.{ dir, "aside" });
    const cwd = std.Io.Dir.cwd();
    for ([_]enum { used, damaged, good }{ .used, .damaged, .good }) |case| {
        switch (case) {
            .used => {},
            .damaged => {
                other.close();
                try cwd.rename(log, cwd, aside, io);
                try cwd.createDirPath(io, log);
            },
            .good => {
                try cwd.deleteDir(io, log);
                try cwd.rename(aside, cwd, log, io);
            },
        }
        try t.typed("/resume\r", 0);
        try ui.act();
        try std.testing.expectEqual(@as(usize, 1), ui.app.list.?.of.sessions.len); // not the open one
        try std.testing.expectEqualStrings(id, ui.app.list.?.of.sessions[0]);
        try see(t, "Session");
        try t.typed("\r", 0);
        try ui.act();
        if (case == .good) break;
        try see(t, if (case == .used) "is in use by another cx process" else "could not open session");
        try expect(ui.conv == mine and ui.app.ledger == &mine.ledger);
        try std.testing.expectEqual(@as(usize, 1), rt.tool_state.shells.liveCount());
        try rt.tool_state.reads.check(io, try readPath(t));
        try std.testing.expectEqualStrings("fake/m", ui.app.model.?);
        try t.typed("\x1b[A", 0);
        try std.testing.expectEqualStrings("mine", ui.app.editor.text.items);
        try t.typed("\x03", 0);
    }
    try see(t, "1 background job stopped");
    try std.testing.expectEqualStrings(id, ui.conv.?.sess.id);
    try std.testing.expectEqual(@as(usize, 0), rt.tool_state.shells.liveCount());
    try std.testing.expectError(error.NotRead, rt.tool_state.reads.check(io, try readPath(t)));
    try std.testing.expectEqualStrings("fake/other", ui.app.model.?);
    try t.typed("\x1b[A", 0);
    try std.testing.expectEqualStrings("theirs", ui.app.editor.text.items);
}

test "R27: commands and a message in one read use no closed session" {
    const t = try TestUi.init("{\"text\":\"Finished.\"}\n");
    defer t.deinit();
    const ui = &t.ui;
    try openWithJob(t);
    var old: [20]u8 = undefined;
    @memcpy(&old, ui.conv.?.sess.id);
    // An answer that the turn did not wait for any more is still there, behind an `ESC`.
    try ui.app.actions.append(std.testing.allocator, .{ .answer = .{ .seq = 1, .answer = .allow } });
    try t.typed("/clear\r/clear\r\x0f/resume\rgo\r", 0);
    try ui.act();
    try expect(ui.app.list == null and ui.turn != null);
    for (0..10_000) |_| {
        try ui.drain();
        if (ui.turn == null) break;
        try std.testing.io.sleep(.fromMilliseconds(1), .awake);
    }
    try expect(!std.mem.eql(u8, &old, ui.conv.?.sess.id));
    try std.testing.expectEqual(@as(usize, 2), ui.conv.?.history.items.len);
    try see(t, "Finished.");
    // And the other way round: opened, then closed again at once.
    try t.typed("/resume\r", 0);
    try ui.act();
    try see(t, "Session");
    try t.typed("\r/clear\r/clear\r", 0);
    try ui.act();
    try std.testing.expectEqual(null, ui.conv);
    try std.testing.expectEqual(null, ui.app.ledger);
}

/// The label of the row that the open list shows as chosen.
fn chosenRow(h: *Harness) ![]const u8 {
    const s = try h.screen();
    const at = std.mem.indexOf(u8, s, "❯ ") orelse return error.NothingChosen;
    var words = std.mem.tokenizeAny(u8, s[at + "❯ ".len ..], " \n");
    return words.next().?;
}

test "R27: Enter and Tab choose only the row that the screen showed as the chosen one" {
    for ([_][]const u8{ "\r", "\t" }) |key| {
        var h = try ready();
        defer h.deinit();
        const a = h.arena.allocator();
        // Before any frame had the list, or had what the filter or an arrow key made of it.
        for ([_][]const u8{ "", "opus", "\x1b[B" }, 0..) |before, i| {
            try h.typed(try std.mem.concat(a, u8, &.{ if (i == 0) "/model\r" else "", before, key, key }));
            try std.testing.expectEqualStrings("fake/m", h.app.model.?);
            try h.has("Model  ");
        }
        // A window that shows no list, from the resize on.
        _ = try h.screen();
        h.app.resized(.{ .cols = 15, .rows = 5 });
        for (0..2) |_| {
            try h.typed(key);
            try std.testing.expectEqualStrings("fake/m", h.app.model.?);
            try std.testing.expect(std.mem.indexOf(u8, try h.screen(), "terminal") != null);
        }
        h.app.resized(.{ .cols = 60, .rows = 20 });
        try h.typed(key);
        try std.testing.expectEqualStrings("fake/m", h.app.model.?);
        const want = try chosenRow(&h);
        try h.typed(key);
        try std.testing.expectEqualStrings(want, h.app.model.?);
        // Esc and Ctrl-C close it at any time.
        for ([_][]const u8{ "\x1b", "\x03" }) |close| {
            try h.typed("/model\r");
            try h.typed(close);
            try std.testing.expectEqual(null, h.app.list);
        }
    }
}

/// Another session with the prompt `theirs`, closed again.
fn addSession(t: *TestUi) !void {
    const rt = t.ui.rt.?;
    var diag: runtime.conversation.Diag = .{};
    const c = try runtime.Conversation.start(&rt.store, rt.root, .{ .new = "fake/other" }, &diag);
    defer c.close();
    try c.sess.append(.{ .message = .{ .role = .user, .text = "theirs" } });
}

test "R27: an Enter that waits while the sessions are listed keeps the open one and its job" {
    const t = try TestUi.init("");
    defer t.deinit();
    const ui = &t.ui;
    try openWithJob(t);
    try addSession(t);
    const mine = ui.conv.?;
    try t.typed("/resume\r", 0);
    try t.pty.write("\r");
    try untilInput(ui);
    try ui.act();
    try ui.paint();
    _ = try t.written();
    try t.typed("", 1); // reads the Enter
    try ui.act();
    try expect(ui.conv == mine and ui.app.list != null);
    try std.testing.expectEqual(@as(usize, 1), ui.rt.?.tool_state.shells.liveCount());
    // Now the user has seen it.
    try ui.paint();
    _ = try t.written();
    try t.typed("\r", 2);
    try ui.act();
    try expect(ui.conv != mine and ui.app.list == null);
    try std.testing.expectEqualStrings("fake/other", ui.app.model.?);
}

test "R24, R27: a message right behind /clear or a chosen session is the next session's" {
    for ([_]bool{ false, true }) |other| {
        const t = try TestUi.init("{\"text\":\"Finished.\"}\n");
        defer t.deinit();
        const ui = &t.ui;
        try openWithJob(t);
        try addSession(t);
        if (other) {
            try t.typed("/resume\r", 0);
            try ui.act();
            try ui.paint();
        }
        _ = try t.written();
        try t.typed(if (other) "\rnext one\r" else "/clear\rnext one\r", 1);
        try ui.act();
        for (0..10_000) |_| {
            try ui.drain();
            if (ui.turn == null) break;
            try std.testing.io.sleep(.fromMilliseconds(1), .awake);
        }
        try ui.paint();
        const out = try t.written();
        const first = std.mem.lastIndexOf(u8, out, if (other) "theirs" else "new session").?;
        try expect(std.mem.indexOf(u8, out, "background job stopped").? < first);
        try expect(first < std.mem.indexOf(u8, out, "next one").?);
        try t.typed("\x1b[A", 2);
        try std.testing.expectEqualStrings("next one", ui.app.editor.text.items);
        try t.typed("\x1b[A", 2);
        try std.testing.expectEqualStrings(if (other) "theirs" else "next one", ui.app.editor.text.items);
    }
}

test "R10, R24: a queued message that did not fit into the composer again survives /clear and /resume" {
    var h = try ready();
    defer h.deinit();
    const a = h.arena.allocator();
    const half = @import("editor.zig").max_bytes / 2 + 1;
    const queued = try a.alloc(u8, half);
    @memset(queued, 'q');
    const later = try a.alloc(u8, half);
    @memset(later, 'l');
    try h.typed("go\r");
    try h.sent("go");
    try h.typed(try std.mem.concat(a, u8, &.{ "\x1b[200~", queued, "\x1b[201~\r\x1b[200~", later, "\x1b[201~" }));
    try h.typed("\x03");
    try expect(h.action().? == .cancel);
    try h.app.turnEnded(.{ .status = .cancelled }, h.now);
    try printed(&h, "the Up key brings it back");
    try h.app.sessionClosed(0);
    var conv = try earlier(&h, "", &.{ "theirs", "again" });
    defer conv.ledger.deinit();
    try h.app.sessionOpened(&conv);
    try std.testing.expectEqual(half, draft(&h).len);
    try h.typed("\x1b[A");
    try std.testing.expectEqualStrings(queued, draft(&h));
    try h.typed("\x1b[A");
    try std.testing.expectEqualStrings("again", draft(&h));
}

test "R2, R22: /compact takes the rest of the line as its focus, and /help lists it" {
    try std.testing.expectEqualStrings("", parse("/compact").?.compact);
    try std.testing.expectEqualStrings("the parser and its tests", parse("/compact   the parser and its tests \n").?.compact);
    try std.testing.expect(std.mem.indexOf(u8, help_text, "/compact [focus]") != null);
}

test "R9, R31: /hooks and /skills are commands without an argument, and /help lists them" {
    try std.testing.expect(parse("/hooks").? == .hooks);
    try std.testing.expect(parse("/skills").? == .skills);
    try std.testing.expect(parse("/skills x").? == .unknown);
    try std.testing.expect(std.mem.indexOf(u8, help_text, "/hooks") != null);
    try std.testing.expect(std.mem.indexOf(u8, help_text, "/skills") != null);
    try std.testing.expect(std.mem.indexOf(u8, help_text, "/<skill> [text]") != null);
}

test "M3a R28: /mcp is a command without an argument, in /help and in / completion" {
    try std.testing.expect(parse("/mcp").? == .mcp);
    try std.testing.expect(parse("/mcp x").? == .unknown);
    try std.testing.expect(std.mem.indexOf(u8, help_text, "/mcp ") != null);
    for (@import("complete.zig").commands) |c| {
        if (std.mem.eql(u8, c, "/mcp")) break;
    } else return error.NotCompleted;
}

test "ML R4: /model's items: the current model first, then the list without it; what each detail says" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const cat = [_][]const u8{ "anthropic/claude-sonnet-5-5", "fake/m", "fake/x" };
    const items = try modelItems(a, "fake/m", &cat, &.{});
    const labels = [_][]const u8{ "fake/m", "anthropic/claude-sonnet-5-5", "fake/x" };
    const details = [_][]const u8{ "from config", "1.0M context", "from config" };
    try std.testing.expectEqual(labels.len, items.len);
    for (items, labels, details) |it, l, d| {
        try std.testing.expectEqualStrings(l, it.label);
        try std.testing.expectEqualStrings(d, it.detail);
    }
    // A current model in neither the table nor the list has no detail.
    const other = try modelItems(a, "zz/q", &cat, &.{});
    try std.testing.expectEqual(@as(usize, 4), other.len);
    try std.testing.expectEqualStrings("zz/q", other[0].label);
    try std.testing.expectEqualStrings("", other[0].detail);
    // No current model: the list as it is.
    for ([_]?[]const u8{ null, "" }) |none| {
        const plain = try modelItems(a, none, &cat, &.{});
        try std.testing.expectEqual(cat.len, plain.len);
        for (plain, cat) |it, c| try std.testing.expectEqualStrings(c, it.label);
    }
}

test "ML R6: with nothing to list, /model opens no list and says how to get models" {
    var h = Harness.init();
    defer h.deinit();
    try h.app.loaded("", h.now);
    h.app.catalog = &.{};
    try h.typed("/model\r");
    try expect(h.app.list == null);
    try std.testing.expectEqualStrings("no models: sign in with cx auth login <provider>, or list models under provider.<id>.models; /model provider/model takes any model", h.app.notice.?.text);
}

test "ML R3: loading makes the model list once, as runtime.model_list.catalog does, and /model shows it" {
    const t = try TestUi.initWith("", "{\"model\":\"fake/m\",\"provider\":{\"fake\":{\"models\":[\"m\",\"n\"]}}}", null);
    defer t.deinit();
    const got = t.ui.app.catalog.?;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const want = try runtime.model_list.catalog(arena.allocator(), t.ui.rt.?);
    try std.testing.expectEqual(want.len, got.len);
    for (want, got) |w, g| try std.testing.expectEqualStrings(w, g);
    // The test home has no credential, and `fake` has no built-in rows.
    try std.testing.expectEqual(@as(usize, 2), got.len);
    try t.typed("/model\r", 1);
    const l = t.ui.app.list.?;
    try expect(l.of == .models);
    try std.testing.expectEqual(@as(usize, 2), l.picker.items.len);
    for (l.picker.items, [_][]const u8{ "fake/m", "fake/n" }) |it, label| {
        try std.testing.expectEqualStrings(label, it.label);
        try std.testing.expectEqualStrings("from config", it.detail);
    }
}

test "ML R14: /model vertex/<m> and a resumed session's vertex/<m> are google-cloud/<m>" {
    var h = try ready();
    defer h.deinit();
    try h.typed("/model vertex/gemini-2.5-pro\r");
    try std.testing.expectEqualStrings("google-cloud/gemini-2.5-pro", h.app.model.?);
    try printed(&h, "model: google-cloud/gemini-2.5-pro\n");
    var conv = try earlier(&h, "vertex/gemini-2.5-flash", &.{"hi"});
    defer conv.ledger.deinit();
    try h.app.sessionOpened(&conv);
    try std.testing.expectEqualStrings("google-cloud/gemini-2.5-flash", h.app.model.?);
}

test "ML R14: CX_MODEL=vertex/<m>, and a session that recorded vertex/<m>, start on google-cloud/<m>" {
    {
        const t = try TestUi.initExtra("", "{}", &.{}, .{ .env = &.{.{ "CX_MODEL", "vertex/x" }} });
        defer t.deinit();
        try std.testing.expectEqualStrings("google-cloud/x", t.ui.app.model.?);
    }
    const t = try TestUi.initExtra("", "{\"model\":\"fake/m\"}", &.{}, .{ .cont = true, .session_model = "vertex/x" });
    defer t.deinit();
    try expect(t.ui.conv != null);
    try std.testing.expectEqualStrings("google-cloud/x", t.ui.app.model.?);
}

test "ML R10: a model Copilot listed shows Copilot's context, else the table's, else from Copilot; config gives way" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    const cat = [_][]const u8{ "copilot/gpt-4.1", "copilot/gpt-5-mini", "copilot/o9-copilot-only", "fake/x" };
    const fetched = [_]gateway.copilot_models.Entry{
        .{ .id = "gpt-4.1", .context_window = 64_000 },
        .{ .id = "gpt-5-mini", .context_window = null },
        .{ .id = "o9-copilot-only", .context_window = null },
    };
    const items = try modelItems(a, null, &cat, &fetched);
    // `copilot/o9-copilot-only` is in the list but not in the table: without `fetched` it would
    // show `from config`.
    const details = [_][]const u8{ "64.0k context", "128.0k context", "from Copilot", "from config" };
    try std.testing.expectEqual(cat.len, items.len);
    for (items, cat, details) |it, l, d| {
        try std.testing.expectEqualStrings(l, it.label);
        try std.testing.expectEqualStrings(d, it.detail);
    }
}
