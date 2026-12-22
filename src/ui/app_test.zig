//! Tests of `app.zig`, moved out of it (R24 of M2b).
const std = @import("std");
const shared = @import("../shared/shared.zig");
const runtime = @import("../runtime/runtime.zig");
const session = @import("../session/session.zig");
const bridge = @import("bridge.zig");
const editor_mod = @import("editor.zig");
const keys = @import("keys.zig");
const app_mod = @import("app.zig");
const App = app_mod.App;
const Size = @import("tty.zig").Size;
const no_model_text = app_mod.no_model_text;

const Harness = @import("test_ui.zig").Harness;

test "R3, R10, R29: messages wait for loading and for the turn" {
    var h = Harness.init();
    defer h.deinit();
    try h.typed("one\r");
    try h.has("queued: one");
    try h.has("loading…");
    try std.testing.expectEqual(null, h.action());
    try h.app.loaded("fake/m", h.now);
    try h.sent("one");
    try h.typed("two\rthree\r");
    try h.has("a message is already queued\n> three\n");
    try h.app.turnEnded(.{ .status = .done }, h.now);
    try h.sent("two");
    try h.typed("\x7f\x7f\x7f\x7f\x7ffour\rdraft");
    try h.app.turnEnded(.{ .status = .cancelled }, h.now);
    try std.testing.expectEqualStrings("four\ndraft", h.app.editor.text.items);
    _ = try h.screen();
    try std.testing.expectEqualStrings("> one\n\n> two\n\ncancelled\n", h.transcript.items);

    var none = Harness.init();
    defer none.deinit();
    try none.typed("hi\r");
    try none.app.loaded("", none.now);
    try none.has(no_model_text[0..20]);
    try std.testing.expectEqualStrings("hi", none.app.editor.text.items);
    try none.typed("\r");
    try std.testing.expectEqual(null, none.action());
}

test "R12: Ctrl-C clears, then quits within two seconds; Ctrl-D quits; Esc stops a turn" {
    var h = Harness.init();
    defer h.deinit();
    try h.app.loaded("fake/m", h.now);
    try h.typed("x\x03");
    try std.testing.expectEqual(@as(usize, 0), h.app.editor.text.items.len);
    try h.typed("\x03");
    try h.has("press Ctrl-C again to quit");
    h.now += 2001;
    try h.typed("\x03");
    try std.testing.expectEqual(null, h.action());
    h.now += 100;
    try h.typed("\x03");
    try std.testing.expect(h.action().? == .quit);
    try h.typed("\x04");
    try std.testing.expect(h.action().? == .quit);
    try h.typed("a\x04"); // not empty
    try std.testing.expectEqual(null, h.action());
    try h.typed("\r");
    try h.sent("a");
    try h.typed("\x1b");
    try std.testing.expect(h.action().? == .cancel);
    try h.typed("\x04");
    try std.testing.expectEqual(null, h.action());
}

test "R11: a stopped turn that does not end says how to leave; only from then on Ctrl-C leaves" {
    const notice = "still stopping · press Ctrl-C to quit";
    var h = Harness.init();
    defer h.deinit();
    try h.app.loaded("fake/m", h.now);
    for ([_][]const u8{ "\x03\x03", "\x1b" }) |keys_| {
        try h.typed("go\r");
        try h.sent("go");
        h.now += 200;
        try h.typed(keys_);
        h.now += 1499;
        // Pressing it again does not start the wait anew.
        try h.typed("\x03");
        while (h.action()) |a| try std.testing.expect(a == .cancel);
        try std.testing.expect(std.mem.indexOf(u8, try h.screen(), notice) == null);
        try std.testing.expectEqual(@as(?u32, 1), h.app.nextChange(h.now));
        h.now += 1;
        try h.has(notice);
        try std.testing.expectEqual(@as(?u32, 300), h.app.nextChange(h.now)); // the seconds
        h.now += 60_000;
        try h.has(notice);
        try h.typed("\x1b");
        try h.typed("\x04");
        try std.testing.expect(h.action().? == .cancel);
        try std.testing.expectEqual(null, h.action());
        try h.typed("\x03");
        try std.testing.expect(h.action().? == .abandon);
        // It ended after all: Ctrl-C has its usual meaning again.
        try h.app.turnEnded(.{ .status = .cancelled }, h.now);
        try std.testing.expect(std.mem.indexOf(u8, try h.screen(), notice) == null);
        try h.typed("\x03");
        try std.testing.expectEqual(null, h.action());
        h.now += 10_000;
    }
    // A new turn starts without the old one's stop.
    try h.typed("go\r");
    try h.sent("go");
    h.now += 10_000;
    try std.testing.expect(std.mem.indexOf(u8, try h.screen(), notice) == null);
    try h.typed("\x03");
    try std.testing.expect(h.action().? == .cancel);
}

test "R11: the notice about a stuck turn is in every frame, and Ctrl-C leaves only after one" {
    for ([_]Size{ .{ .cols = 60, .rows = 20 }, .{ .cols = 20, .rows = 6 }, .{ .cols = 40, .rows = 7 }, .{ .cols = 15, .rows = 5 } }) |size| {
        var h = Harness.init();
        defer h.deinit();
        try h.app.loaded("fake/m", h.now);
        try h.typed("go\r");
        try h.sent("go");
        for ([_][]const u8{ "1", "2", "3" }) |id| try h.event(.{ .tool_start = .{ .id = id, .name = "read", .arg = "ff" } });
        try h.event(.{ .retry = .{ .attempt = 1, .delay_ms = 1, .reason = "x" } });
        try h.typed("queued\r\x1b[200~a\rb\rc\rd\x1b[201~");
        h.app.size = size;
        _ = try h.screen();
        try h.typed("\x03");
        h.now += 1800; // the program stood still
        try h.typed("\x03");
        while (h.action()) |a| try std.testing.expect(a == .cancel);
        try h.has("still stopping");
        try h.typed("\x03");
        try std.testing.expect(h.action().? == .abandon);
    }
}

test "LA R4: while a turn runs cx wakes once a second, on the turn's seconds, not also on the activity's" {
    var h = Harness.init();
    defer h.deinit();
    try h.app.loaded("fake/m", h.now);
    try h.typed("go\r");
    try h.sent("go");
    h.now += 400;
    // The activity changes 400 ms into the turn; no row shows its own seconds.
    try h.event(.thinking);
    try std.testing.expectEqual(@as(?u32, 600), h.app.nextChange(h.now));
    h.now += 600;
    try h.has("• thinking · 1 s");
    try std.testing.expectEqual(@as(?u32, 1000), h.app.nextChange(h.now));
}

test "R21: progress counts whole seconds; a reply that starts over says so" {
    var h = Harness.init();
    defer h.deinit();
    try h.app.loaded("fake/m", h.now);
    try h.typed("go\r");
    try h.sent("go");
    // LA R4: the turn's time, not the activity's.
    try h.has("• waiting for the model · 0 s");
    try std.testing.expectEqual(@as(?u32, 1000), h.app.nextChange(h.now));
    h.now += 999;
    try h.has("• waiting for the model · 0 s");
    try std.testing.expectEqual(@as(?u32, 1), h.app.nextChange(h.now));
    h.now += 1;
    try h.has("• waiting for the model · 1 s");
    try h.event(.thinking);
    try h.has("• thinking · 1 s");
    try h.text("First block.\n\nSecond");
    try h.has("Second\n\n• writing · 1 s");
    try h.event(.{ .retry = .{ .attempt = 1, .delay_ms = 1500, .reason = "transport" } });
    try h.has("• retry 1 in 1.5 s: transport · 1 s");
    try h.text("All of it.");
    try h.event(.{ .reply_end = null });
    try h.event(.{ .tool_start = .{ .id = "1", .name = "shell", .arg = "sleep 9" } });
    h.now += 3000;
    // LA R4, R5: the status row stays while a tool runs; the tool's row is under it, with its own seconds.
    try h.has("• waiting for the model · 4 s\n  • shell  sleep 9  3 s\n");
    try h.event(.{ .tool_end = .{ .id = "1", .handle = null, .card = .{ .name = "shell", .arg = "sleep 9", .status = .ok, .elapsed_ms = 3000, .content = "" } } });
    try h.event(.{ .failure = "no\x1b[2J more" });
    try h.app.turnEnded(.{ .status = .failed }, h.now);
    try std.testing.expectEqual(null, h.app.nextChange(h.now));
    _ = try h.screen();
    // LA R7: the turn ran a tool, so its last line says how long it took and how it ended.
    try std.testing.expectEqualStrings("> go\n\nFirst block.\n\nthe reply starts over\n\nAll of it.\n\n✓ shell  sleep 9  (3.0 s)\n\nerror: no more\nfailed after 4 s · 1 tool\n", h.transcript.items);
}

test "R10, R11: Esc keeps the queued message back, also when the turn was done by then" {
    var h = Harness.init();
    defer h.deinit();
    try h.app.loaded("fake/m", h.now);
    try h.typed("one\r");
    try h.sent("one");
    try h.typed("two\r\x1b");
    try std.testing.expect(h.action().? == .cancel);
    try h.app.turnEnded(.{ .status = .done }, h.now);
    try std.testing.expectEqual(null, h.action());
    try std.testing.expectEqualStrings("two", h.app.editor.text.items);
    // Only that turn was stopped.
    try h.typed("\r");
    try h.sent("two");
    try h.typed("three\r");
    try h.app.turnEnded(.{ .status = .done }, h.now);
    try h.sent("three");
}

test "R8: pieces of one reply are one text, and cut messages are made whole" {
    var h = Harness.init();
    defer h.deinit();
    try h.app.loaded("fake/m", h.now);
    try h.typed("go\r");
    try h.sent("go");
    for ([_][]const u8{ "One caf\xc3", "\xa9, \x1b[3", "1mno colour", ", one\n", "block.\n\nNext" }) |piece| try h.text(piece);
    try h.has("Next\n\n• writing");
    try h.event(.{ .retry = .{ .attempt = 2, .delay_ms = 61_000, .reason = "a\nb\x1b[2J caf\xc3" } });
    try h.has("• retry 2 in 1 min 01 s: a b caf\u{fffd} · 0 s\n");
    try h.event(.{ .failure = "no caf\xc3" });
    _ = try h.screen();
    try std.testing.expectEqualStrings("> go\n\nOne café, no colour, one block.\n\nthe reply starts over\nerror: no caf\u{fffd}\n", h.transcript.items);
}

test "R28: prompts of an earlier run come back without what could steer the terminal" {
    const gpa = std.testing.allocator;
    var h = Harness.init();
    defer h.deinit();
    // `resumed` uses only these two.
    var conv: runtime.Conversation = undefined;
    conv.ledger = .init(gpa);
    defer conv.ledger.deinit();
    conv.history = .empty;
    defer conv.history.deinit(gpa);
    for ([_][]const u8{ "\x1b]0;title\x07first\u{202e}", "\x1b[31m/second\x9b" }) |text| try conv.history.append(gpa, .{ .role = .user, .text = text });
    try h.app.resumed(&conv);
    try h.app.loaded("fake/m", h.now);
    _ = try h.screen();
    try std.testing.expectEqualStrings("1 earlier messages\n\n> /second\u{fffd}\n", h.transcript.items);
    try h.typed("\x1b[A");
    try std.testing.expectEqualStrings("//second\u{fffd}", h.app.editor.text.items);
    try h.typed("\x1b[A");
    try std.testing.expectEqualStrings("first", h.app.editor.text.items);
}

test "R14, R15, R25: early input goes to the draft, and the answer comes later" {
    var h = Harness.init();
    defer h.deinit();
    try h.app.loaded("fake/m", h.now);
    try h.typed("go\r");
    try h.sent("go");
    const call: shared.chat.ToolCall = .{ .id = "1", .name = "shell", .args_json = "{\"command\":\"rm \\u001b[8mx\"}" };
    try h.event(.{ .permission = .{ .seq = 9, .call = call, .preview = null } });
    try h.typed("y\r"); // before it is painted
    try h.has("Allow shell?\n  rm \\x1b[8mx\ny once");
    h.now += 299;
    try h.typed("y\r");
    try std.testing.expectEqual(null, h.action());
    // A paste that began in time to be early, cut everywhere.
    var d: keys.Decoder = .{};
    for ("\x1b[200~y\ry\x1b[201~", 0..) |b, i| {
        if (i == 8) h.now += 400;
        var one: []const u8 = &.{b};
        while (d.next(&one)) |ev| try h.app.input(ev, h.now);
    }
    try std.testing.expectEqual(null, h.action());
    try h.typed("\r\x1b[200~y\x1b[201~");
    try std.testing.expectEqual(null, h.action());
    h.now += 1000;
    try h.typed("y");
    const a = h.action().?.answer;
    try std.testing.expectEqual(@as(u64, 9), a.seq);
    try std.testing.expect(a.answer == .allow);
    try h.has("> yyy\n  yy\n");

    // Esc stops the turn at any time.
    try h.event(.{ .permission = .{ .seq = 10, .call = call, .preview = null } });
    try h.typed("\x1b");
    try std.testing.expect(h.action().? == .cancel);
    try h.has("> yyy\n");
}

test "R15: a paste belongs to the question that was open when it began" {
    var h = Harness.init();
    defer h.deinit();
    try h.app.loaded("fake/m", h.now);
    try h.typed("go\r");
    try h.sent("go");
    const options = [_][]const u8{ "red", "blue" };
    var d: keys.Decoder = .{};
    const feed = struct {
        fn f(x: *Harness, dec: *keys.Decoder, bytes: []const u8) !void {
            var left = bytes;
            while (dec.next(&left)) |ev| try x.app.input(ev, x.now);
        }
    }.f;
    try feed(&h, &d, "\x1b[200~1"); // before there is a question
    for ([_]u64{ 1, 2 }) |seq| {
        try h.event(.{ .question = .{ .seq = seq, .text = "Which?", .options = &options } });
        _ = try h.screen();
        h.now += 1000;
        try feed(&h, &d, "\x1b[201~\r");
        try std.testing.expectEqual(null, h.action());
        try std.testing.expectEqual(null, h.app.prompt.?.selected);
        if (seq == 1) try feed(&h, &d, "\x1b[200~1"); // for the first question, ends in the second
    }
    try std.testing.expectEqualStrings("11", h.app.editor.text.items);
    try feed(&h, &d, "\x1b[200~2\x1b[201~\r");
    const a = h.action().?.answer;
    defer std.testing.allocator.free(a.answer.text);
    try std.testing.expectEqualStrings("blue", a.answer.text);
}

test "R14, R15: a prompt that went off the screen cannot be answered" {
    var h = Harness.init();
    defer h.deinit();
    try h.app.loaded("fake/m", h.now);
    try h.typed("go\r");
    try h.sent("go");
    try h.event(.{ .permission = .{ .seq = 1, .call = .{ .id = "1", .name = "shell", .args_json = "{\"command\":\"" ++ shared.text.repeat("l\\n", 60) ++ "\"}" }, .preview = null } });
    _ = try h.screen();
    h.now += 1000;
    h.app.size = .{ .cols = 10, .rows = 20 };
    _ = try h.screen();
    try h.typed("y");
    try std.testing.expectEqual(null, h.action());
    h.app.size = .{ .cols = 20, .rows = 6 };
    try h.has("Allow shell?\n  l\n60 more lines, Ctrl\ntoo small · n no\n");
    h.now += 1000;
    try h.typed("\x0f"); // Ctrl-O
    _ = try h.screen();
    try std.testing.expectEqual(@as(usize, 60), std.mem.count(u8, h.transcript.items, "\n  l"));
    // It is there, but with too little of the command.
    try h.typed("y");
    try std.testing.expectEqual(null, h.action());
    h.app.size = .{ .cols = 20, .rows = 7 };
    try h.has("Allow shell?\n  l\n  l\n59 more lines, Ctrl\ny once");
    h.now += 299;
    try h.typed("y");
    try std.testing.expectEqual(null, h.action());
    h.now += 1000;
    h.app.size = .{ .cols = 20, .rows = 6 };
    _ = try h.screen();
    try h.typed("n");
    try std.testing.expect(h.action().?.answer.answer == .deny);
    try std.testing.expectEqualStrings("yyy", h.app.editor.text.items);
}

test "R16, R20: a question keeps the draft, and Ctrl-O prints a call's output" {
    var h = Harness.init();
    defer h.deinit();
    try h.app.loaded("fake/m", h.now);
    try h.typed("\x0f");
    try h.has("no tool has run yet");
    try h.typed("go\rdraft");
    try h.sent("go");
    const options = [_][]const u8{ "red", "blue" };
    try h.event(.{ .question = .{ .seq = 4, .text = "Which?", .options = &options } });
    try h.has("Which?\n  1. red\n  2. blue\n> \n");
    h.now += 300;
    try h.typed("2");
    try h.has("❯ 2. blue\n> 2\n");
    try h.typed("\r");
    const a = h.action().?.answer;
    defer std.testing.allocator.free(a.answer.text);
    try std.testing.expectEqualStrings("blue", a.answer.text);
    try h.has("> draft");
    try h.event(.{ .tool_end = .{ .id = "1", .handle = null, .card = .{ .name = "shell", .arg = "ls", .status = .ok, .elapsed_ms = 1, .content = "1\n2\n3\n4\n5\n6\n7" } } });
    try h.typed("\x0f");
    _ = try h.screen();
    try std.testing.expect(std.mem.endsWith(u8, h.transcript.items, "output of shell  ls:\n  1\n  2\n  3\n  4\n  5\n  6\n  7\n"));
    try h.event(.{ .tool_end = .{ .id = "1", .handle = "b0123456789abcdef", .card = .{ .name = "shell", .arg = "ls", .status = .ok, .elapsed_ms = 1, .content = "cut" } } });
    try h.typed("\x0f");
    const r = h.action().?.read_output;
    defer std.testing.allocator.free(r);
    try std.testing.expectEqualStrings("b0123456789abcdef", r);
}

test "the cursor is never past the end of its row's text" {
    var h = Harness.init();
    defer h.deinit();
    try h.app.loaded("fake/m", h.now);
    try h.typed("\x1b[200~ab \t界界界 e\u{301}\r\r👩‍👩‍👧 long words that wrap around the edge\t\r界\x1b[201~");
    for ([_]u16{ 20, 21, 22, 23, 60 }) |cols| for ([_]u16{ 6, 20 }) |rows| {
        h.app.size = .{ .cols = cols, .rows = rows };
        for (0..80) |_| {
            _ = try h.screen(); // checks the cursor
            try h.typed("\x1b[D");
        }
        try h.typed(shared.text.repeat("\x1b[B", 12) ++ "\x05");
        _ = try h.screen();
    };
}

test "R7, R24: small terminals, and a composer of many lines" {
    var h = Harness.init();
    defer h.deinit();
    try h.app.loaded("fake/m", h.now);
    try h.app.note("kept", .{});
    h.app.size = .{ .cols = 15, .rows = 20 };
    try std.testing.expectEqualStrings("cx: terminal \ntoo small\n", try h.screen());
    try std.testing.expectEqual(@as(usize, 0), h.transcript.items.len);
    h.app.size = .{ .cols = 30, .rows = 8 };
    try h.typed("\x1b[200~" ++ shared.text.repeat("line\r", 100) ++ "\x1b[201~");
    _ = try h.screen(); // checks the height
    try std.testing.expectEqualStrings("kept\n", h.transcript.items);
    try std.testing.expectEqual(null, h.action());
    try h.typed("\x1b[200~" ++ shared.text.repeat("x", editor_mod.max_bytes) ++ "\x1b[201~");
    try h.has("that does not fit");
}

test "out of memory at any point of input and turns frees everything once" {
    const run = struct {
        fn run(gpa: std.mem.Allocator) !void {
            var app: App = .init(gpa, .{ .cols = 60, .rows = 20 });
            defer app.deinit();
            var conv_ledger: runtime.Ledger = .init(gpa);
            defer conv_ledger.deinit();
            app.ledger = &conv_ledger;
            const type_ = struct {
                fn type_(a: *App, text: []const u8, now: i64) !void {
                    var d: keys.Decoder = .{};
                    var left = text;
                    while (d.next(&left)) |ev| try a.input(ev, now);
                    while (d.escPending()) if (d.flush()) |ev| try a.input(ev, now);
                }
            }.type_;
            try type_(&app, "early\r", 0);
            try app.loaded("fake/m", 1); // sends it
            try type_(&app, "\x1b[200~two\rlines\x1b[201~\r", 2); // queued
            var item: bridge.Item = .{ .arena = .init(std.testing.allocator), .what = .{ .tool_start = .{ .id = "1", .name = "read", .arg = "a" } } };
            defer item.deinit();
            try app.report(&item, 3);
            item.what = .{ .retry = .{ .attempt = 1, .delay_ms = 10, .reason = "http 503" } };
            try app.report(&item, 3);
            item.what = .{ .tool_end = .{ .id = "1", .handle = null, .card = .{ .name = "read", .arg = "a", .status = .ok, .elapsed_ms = 1, .content = "x" } } };
            try app.report(&item, 4);
            // One answer of each kind, and all that Ctrl-O prints.
            var asked: bridge.Item = .{ .arena = .init(std.testing.allocator), .what = .{ .permission = .{ .seq = 1, .call = .{ .id = "2", .name = "shell", .args_json = "{\"command\":\"a\"}" }, .preview = null } } };
            defer asked.deinit();
            try app.report(&asked, 5);
            asked.what = .{ .question = .{ .seq = 2, .text = "Which?", .options = &.{ "red", "blue" } } };
            var frames = std.heap.ArenaAllocator.init(gpa);
            defer frames.deinit();
            _ = try app.frame(frames.allocator(), 5);
            _ = app.promptShown(5);
            try type_(&app, "e\x1b[200~arly\x1b[201~", 5);
            try type_(&app, "\x0fy", 400);
            try app.report(&asked, 400);
            _ = try app.frame(frames.allocator(), 400);
            _ = app.promptShown(400);
            try type_(&app, "\x1b[200~2\x1b[201~\r", 800);
            app.wroteFinished();
            try type_(&app, "\x0f", 800);
            item.what = .{ .tool_end = .{ .id = "1", .handle = "b0123456789abcdef", .card = .{ .name = "read", .arg = "a", .status = .ok, .elapsed_ms = 1, .content = "x" } } };
            try app.report(&item, 800);
            app.wroteFinished();
            try type_(&app, "\x0f", 800);
            try std.testing.expect(app.actions.getLast() == .read_output);
            try app.turnEnded(.{ .status = .done }, 800); // sends the queued one
            try type_(&app, "three\rdraft\x1b", 6);
            try app.turnEnded(.{ .status = .cancelled }, 7); // takes it back
            try type_(&app, "\x03\x1b[A\x03\x03\x03", 8);
            try std.testing.expect(app.actions.getLast() == .quit);
        }
    }.run;
    try std.testing.checkAllAllocationFailures(std.testing.allocator, run, .{});
}

test "R2, R21: /compact runs like a turn, with its spinner, then one dim line" {
    var h = Harness.init();
    defer h.deinit();
    try h.app.loaded("fake/m", h.now);
    try h.typed("/compact the parser\r");
    const a = h.action().?;
    try std.testing.expectEqualStrings("the parser", a.compact);
    std.testing.allocator.free(a.compact);
    try std.testing.expectEqualStrings("", h.app.editor.text.items);
    try h.has("compacting…");
    // Refused while it runs, like /model.
    try h.typed("/compact\r");
    try h.has("not while a turn runs; Esc stops it");
    try std.testing.expectEqual(null, h.action());
    h.app.editor.clear();
    try h.event(.compacting);
    try h.event(.{ .compacted = .{ .before = 25_010, .after = 1_200, .model = "anthropic/claude-haiku-5-5", .fallback = null } });
    try h.app.turnEnded(.{ .status = .done }, h.now);
    _ = try h.screen();
    try std.testing.expect(std.mem.indexOf(u8, h.transcript.items, "compacted: 25k → 1k tokens (summary by claude-haiku-5-5)\n") != null);

    try h.typed("/compact\r");
    std.testing.allocator.free(h.action().?.compact);
    // A short reason: the screen is 60 columns wide, and a longer line would wrap.
    try h.event(.{ .compacted = .{ .before = 30_000, .after = 29_000, .model = "", .fallback = "x" } });
    try h.app.turnEnded(.{ .status = .done }, h.now);
    _ = try h.screen();
    try std.testing.expect(std.mem.indexOf(u8, h.transcript.items, "couldn't summarise: x; dropped old tool output instead\n") != null);
}

test "R18: after a compaction the footer shows the new estimate; its usage goes to its model" {
    var h = Harness.init();
    defer h.deinit();
    var ledger = runtime.Ledger.init(std.testing.allocator);
    defer ledger.deinit();
    h.app.ledger = &ledger;
    try h.app.loaded("fake/m", h.now);
    try h.event(.{ .usage = .{ .record = .{ .input_tokens = 50_000 }, .context_tokens = 50_000 } });
    try h.event(.{ .usage = .{ .record = .{ .input_tokens = 900, .output_tokens = 100 }, .context_tokens = 0, .model = "fake/small" } });
    try std.testing.expectEqual(@as(?u64, 50_000), ledger.context_tokens);
    try std.testing.expectEqual(@as(usize, 2), ledger.rows.items.len);
    try std.testing.expectEqualStrings("fake/small", ledger.rows.items[1].model);
    try h.event(.{ .compacted = .{ .before = 50_000, .after = 3_000, .model = "fake/small", .fallback = null } });
    try std.testing.expectEqual(@as(?u64, 3_000), ledger.context_tokens);
}

test "R5: a resumed compacted session shows and recalls the quoted messages, not the summary" {
    const gpa = std.testing.allocator;
    var h = Harness.init();
    defer h.deinit();
    // `resumed` uses only these two.
    var conv: runtime.Conversation = undefined;
    conv.ledger = .init(gpa);
    defer conv.ledger.deinit();
    conv.history = .empty;
    defer conv.history.deinit(gpa);
    try conv.history.append(gpa, .{ .role = .user, .text = "THE RENDERED SUMMARY", .compacted = .{ .quoted = &.{ "first ask", "second ask" }, .summary = "S" } });
    try conv.history.append(gpa, .{ .role = .assistant, .text = "Understood." });
    try h.app.resumed(&conv);
    try h.app.loaded("fake/m", h.now);
    _ = try h.screen();
    try std.testing.expect(std.mem.indexOf(u8, h.transcript.items, "RENDERED") == null);
    try std.testing.expect(std.mem.indexOf(u8, h.transcript.items, "> second ask\n") != null);
    try h.typed("\x1b[A");
    try std.testing.expectEqualStrings("second ask", h.app.editor.text.items);
    try h.typed("\x1b[A");
    try std.testing.expectEqualStrings("first ask", h.app.editor.text.items);

    // A message after the summary is the prompt shown; the quoted ones come back before it.
    h.app.editor.clear();
    try conv.history.append(gpa, .{ .role = .user, .text = "third ask" });
    try h.app.resumed(&conv);
    _ = try h.screen();
    try std.testing.expect(std.mem.indexOf(u8, h.transcript.items, "> third ask\n") != null);
    try std.testing.expect(std.mem.indexOf(u8, h.transcript.items, "RENDERED") == null);
}

test "M2c R22: a resumed session shows and recalls what the user typed, and leaves out a Stop hook's feedback" {
    const gpa = std.testing.allocator;
    var h = Harness.init();
    defer h.deinit();
    // `resumed` uses only these two.
    var conv: runtime.Conversation = undefined;
    conv.ledger = .init(gpa);
    defer conv.ledger.deinit();
    conv.history = .empty;
    defer conv.history.deinit(gpa);
    try conv.history.appendSlice(gpa, &.{
        .{ .role = .user, .text = "/plain" },
        .{ .role = .assistant, .text = "one" },
        .{ .role = .user, .text = "<skill name=\"review\">\nSKILL BODY\n</skill>\n\nfix it", .shown = "/review fix it" },
        .{ .role = .assistant, .text = "two" },
        .{ .role = .user, .text = "<hook_output event=\"Stop\">FEEDBACK</hook_output>", .shown = "" },
        .{ .role = .assistant, .text = "three" },
    });
    try h.app.resumed(&conv);
    try h.app.loaded("fake/m", h.now);
    _ = try h.screen();
    try std.testing.expectEqualStrings("2 earlier messages\n\n> /review fix it\n\nthree\n", h.transcript.items);
    // Up gives the typed text as it was typed, skips the feedback, and doubles the `/` of a
    // message that was sent as text.
    try h.typed("\x1b[A");
    try std.testing.expectEqualStrings("/review fix it", h.app.editor.text.items);
    try h.typed("\x1b[A");
    try std.testing.expectEqualStrings("//plain", h.app.editor.text.items);
}

test "M2c R22: after a compaction, Up gives a skill message back as it was typed, and an old summary as before" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const before = [_]shared.chat.Message{
        .{ .role = .user, .text = "/plain" },
        .{ .role = .assistant, .text = "one" },
        .{ .role = .user, .text = "<skill name=\"review\">\nSKILL BODY\n</skill>\n\nfix it", .shown = "/review fix it" },
        .{ .role = .assistant, .text = "two" },
        .{ .role = .user, .text = "<hook_output event=\"Stop\">FEEDBACK</hook_output>", .shown = "" },
        .{ .role = .assistant, .text = "three" },
        .{ .role = .user, .text = "last" },
    };
    // An old log never had skill text or `shown`.
    const old_hist = [_]shared.chat.Message{ before[0], before[1], before[6] };
    for ([_]bool{ true, false }) |typed| {
        var h = Harness.init();
        defer h.deinit();
        var conv: runtime.Conversation = undefined;
        conv.ledger = .init(gpa);
        defer conv.ledger.deinit();
        conv.history = .empty;
        defer conv.history.deinit(gpa);
        // What the live compactor (`quotes_typed` true) and an old record (false) build.
        const hist: []const shared.chat.Message = if (typed) &before else &old_hist;
        const k: u64 = if (typed) 6 else 2;
        try conv.history.appendSlice(gpa, try session.compact_apply.apply(arena.allocator(), hist, .{ .keep_from = k, .summary = "S", .quotes_typed = typed }));
        try h.app.resumed(&conv);
        try h.app.loaded("fake/m", h.now);
        _ = try h.screen();
        try std.testing.expect(std.mem.indexOf(u8, h.transcript.items, "SKILL BODY") == null);
        try std.testing.expect(std.mem.indexOf(u8, h.transcript.items, "> last\n") != null);
        try h.typed("\x1b[A");
        try std.testing.expectEqualStrings("last", h.app.editor.text.items);
        if (typed) {
            try h.typed("\x1b[A");
            try std.testing.expectEqualStrings("/review fix it", h.app.editor.text.items);
        }
        try h.typed("\x1b[A");
        try std.testing.expectEqualStrings("//plain", h.app.editor.text.items);
    }
}

test "M2c R22: a typed //x shows as /x, live and resumed, and Up gives //x back" {
    const gpa = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    {
        var h = Harness.init();
        defer h.deinit();
        try h.app.loaded("fake/m", h.now);
        try h.typed("//x\r");
        try h.sent("/x");
        _ = try h.screen();
        try std.testing.expect(std.mem.indexOf(u8, h.transcript.items, "> /x\n") != null);
    }
    // With hook context, the log has `shown` as typed; and a summary quotes it as typed.
    const hist = [_]shared.chat.Message{
        .{ .role = .user, .text = "<hook_output event=\"SessionStart\">c</hook_output>\n\n/x", .shown = "//x" },
        .{ .role = .assistant, .text = "one" },
        .{ .role = .assistant, .text = "two" }, // kept by the compaction
    };
    for ([_]bool{ false, true }) |compacted| {
        var h = Harness.init();
        defer h.deinit();
        var conv: runtime.Conversation = undefined;
        conv.ledger = .init(gpa);
        defer conv.ledger.deinit();
        conv.history = .empty;
        defer conv.history.deinit(gpa);
        if (compacted)
            try conv.history.appendSlice(gpa, try session.compact_apply.apply(arena.allocator(), &hist, .{ .keep_from = 2, .summary = "S", .quotes_typed = true }))
        else
            try conv.history.appendSlice(gpa, &hist);
        try h.app.resumed(&conv);
        try h.app.loaded("fake/m", h.now);
        _ = try h.screen();
        try std.testing.expect(std.mem.indexOf(u8, h.transcript.items, "> /x\n") != null);
        try std.testing.expect(std.mem.indexOf(u8, h.transcript.items, "//x") == null);
        try h.typed("\x1b[A");
        try std.testing.expectEqualStrings("//x", h.app.editor.text.items);
    }
}

test "M3b R24: a running task shows its last call; its card lists the calls and ends with the status" {
    var h = Harness.init();
    defer h.deinit();
    try h.app.loaded("fake/m", h.now);
    try h.typed("go\r");
    try h.sent("go");
    try h.event(.{ .tool_start = .{ .id = "t1", .name = "task", .arg = "Find auth · explore" } });
    try h.event(.{ .child = .{ .task_id = "t1", .line = "✓ read  a.zig" } });
    try h.event(.{ .child = .{ .task_id = "t1", .line = "✓ grep  login" } });
    h.now += 2000;
    try h.has("• task  Find auth · explore  2 s\n    ✓ grep  login\n");
    try h.event(.{ .tool_end = .{ .id = "t1", .handle = null, .card = .{ .name = "task", .arg = "Find auth · explore", .status = .ok, .elapsed_ms = 2000, .content = "task_id: 0123456789abcdef0123\nagent: explore\nstatus: done\n\nFound it." } } });
    try h.app.turnEnded(.{ .status = .done }, h.now);
    _ = try h.screen();
    try std.testing.expect(std.mem.indexOf(u8, h.transcript.items, "✓ task  Find auth · explore  (2.0 s)\n  ✓ read  a.zig\n  ✓ grep  login\n  done · 2 tool calls · 2.0 s\n") != null);
    try std.testing.expectEqual(null, h.app.task_lines.last("t1"));
}

test "C1 R11: Ctrl-O wraps the first 256 KiB of an output and prints at most 2000 rows" {
    var h = Harness.init();
    defer h.deinit();
    // Every line fits one row: "  " and 83 columns in 99.
    h.app.size = .{ .cols = 100, .rows = 20 };
    try h.app.loaded("fake/m", h.now);
    try h.event(.{ .tool_end = .{ .id = "1", .handle = "b0123456789abcdef", .card = .{ .name = "shell", .arg = "ls", .status = .ok, .elapsed_ms = 1, .content = "cut" } } });
    _ = h.action(); // nothing asked yet; keeps the queue empty
    const line = shared.text.repeat("x", 83) ++ "\n";
    // 100,000 lines, 8,400,000 bytes, as `Ui.readOutput` would pass them before C1.
    const big = try std.testing.allocator.alloc(u8, 100_000 * line.len);
    defer std.testing.allocator.free(big);
    for (0..100_000) |i| @memcpy(big[i * line.len ..][0..line.len], line);
    try h.app.output(big, big.len);
    _ = try h.screen();
    // 262,144 bytes are 3,120 whole lines and 64 bytes of the next: 3,121 rows, 2,000 printed.
    try std.testing.expectEqual(@as(usize, 2000), std.mem.count(u8, h.transcript.items, "  " ++ shared.text.repeat("x", 83) ++ "\n"));
    try std.testing.expect(std.mem.endsWith(u8, h.transcript.items, "only the first 2000 rows are shown; 1121 more rows\nonly the first 262144 of 8400000 bytes are shown\n"));
    // A short output prints all its rows and no note.
    try h.event(.{ .tool_end = .{ .id = "2", .handle = null, .card = .{ .name = "shell", .arg = "ls", .status = .ok, .elapsed_ms = 1, .content = "a\nb" } } });
    try h.typed("\x0f");
    _ = try h.screen();
    try std.testing.expect(std.mem.endsWith(u8, h.transcript.items, "output of shell  ls:\n  a\n  b\n"));
}

test "C1 R11: a cut inside a UTF-8 character moves back to its start" {
    var h = Harness.init();
    defer h.deinit();
    try h.app.loaded("fake/m", h.now);
    try h.event(.{ .tool_end = .{ .id = "1", .handle = "b0123456789abcdef", .card = .{ .name = "shell", .arg = "ls", .status = .ok, .elapsed_ms = 1, .content = "cut" } } });
    _ = h.action();
    // 262,143 bytes of "a", then "é" (2 bytes): byte 262,144 is inside the "é".
    const big = try std.testing.allocator.alloc(u8, app_mod.max_output_shown_bytes + 1);
    defer std.testing.allocator.free(big);
    @memset(big, 'a');
    @memcpy(big[app_mod.max_output_shown_bytes - 1 ..], "é");
    try h.app.output(big, big.len);
    _ = try h.screen();
    try std.testing.expect(std.mem.endsWith(u8, h.transcript.items, "only the first 262143 of 262145 bytes are shown\n"));
    try std.testing.expect(std.mem.indexOf(u8, h.transcript.items, "é") == null);
}

test "LA R4, R6: the status row stays while tools run; in 8 rows each tool gets one row, then + 2 more running" {
    var h = Harness.init();
    defer h.deinit();
    try h.app.loaded("fake/m", h.now);
    try h.typed("go\r");
    try h.sent("go");
    for ([_][]const u8{ "1", "2", "3", "4" }, [_][]const u8{ "a", "b", "c", "d" }) |id, arg| try h.event(.{ .tool_start = .{ .id = id, .name = "read", .arg = arg } });
    h.now += 2000;
    try h.has("• waiting for the model · 2 s\n  • read  a  2 s\n  • read  b  2 s\n  • read  c  2 s\n  • read  d  2 s\n");
    // A composer of three lines, and 8 rows for the region.
    try h.typed("\x1b[200~x\ry\rz\x1b[201~");
    h.app.size = .{ .cols = 60, .rows = 9 };
    const s = try h.screen();
    errdefer std.debug.print("{s}", .{s});
    try std.testing.expect(std.mem.startsWith(u8, s, "• waiting for the model · 2 s\n  • read  a  2 s\n  • read  b  2 s\n  + 2 more running\n> x\n  y\n  z\nfake/m"));
    // The turn's end ends its rows.
    try h.app.turnEnded(.{ .status = .done }, h.now);
    try std.testing.expect(h.app.turn == null);
    try std.testing.expectEqual(null, h.app.nextChange(h.now));
}

test "LA R7, R8: a turn with tools ends with one dim line: a task as one, two files, a compaction's tokens; without tools, none" {
    var h = Harness.init();
    defer h.deinit();
    // Wide enough for the line in one row.
    h.app.size = .{ .cols = 100, .rows = 20 };
    try h.app.loaded("fake/m", h.now);
    // No tool: no line, also when the turn is stopped.
    try h.typed("one\r");
    try h.sent("one");
    try h.text("Hi.");
    try h.event(.{ .usage = .{ .record = .{ .input_tokens = 100, .output_tokens = 5 }, .context_tokens = 105 } });
    try h.app.turnEnded(.{ .status = .done }, h.now);
    try h.typed("two\r");
    try h.sent("two");
    try h.app.turnEnded(.{ .status = .cancelled }, h.now);
    _ = try h.screen();
    try std.testing.expect(std.mem.indexOf(u8, h.transcript.items, "done in") == null);
    try std.testing.expect(std.mem.indexOf(u8, h.transcript.items, "stopped after") == null);

    try h.typed("three\r");
    try h.sent("three");
    try h.event(.{ .tool_start = .{ .id = "t1", .name = "task", .arg = "Find · explore" } });
    try h.event(.{ .child = .{ .task_id = "t1", .line = "✓ edit  x.zig" } });
    try h.event(.{ .tool_end = .{ .id = "t1", .handle = null, .card = .{ .name = "task", .arg = "Find · explore", .status = .ok, .elapsed_ms = 5, .content = "task_id: 0123456789abcdef0123\nagent: explore\nstatus: done\n\nDone." } } });
    try h.event(.{ .tool_end = .{ .id = "e1", .handle = null, .card = .{ .name = "edit", .arg = "a.zig", .status = .ok, .elapsed_ms = 1, .content = "", .summary = "+2 \u{2212}1", .change = .{ .added = 2, .removed = 1, .paths = &.{"a.zig"} } } } });
    try h.event(.{ .tool_end = .{ .id = "e2", .handle = null, .card = .{ .name = "edit", .arg = "a.zig", .status = .ok, .elapsed_ms = 1, .content = "", .summary = "+1 \u{2212}0", .change = .{ .added = 1, .paths = &.{"a.zig"} } } } });
    try h.event(.{ .tool_end = .{ .id = "w1", .handle = null, .card = .{ .name = "write", .arg = "b.zig", .status = .ok, .elapsed_ms = 1, .content = "", .summary = "new, +3", .change = .{ .added = 3, .paths = &.{"b.zig"} } } } });
    try h.event(.{ .tool_end = .{ .id = "e3", .handle = null, .card = .{ .name = "edit", .arg = "c.zig", .status = .failed, .elapsed_ms = 1, .content = "no match", .change = .{ .added = 9, .removed = 9, .paths = &.{"c.zig"} } } } });
    // A compaction in the turn: its usage counts.
    try h.event(.compacting);
    try h.event(.{ .usage = .{ .record = .{ .input_tokens = 2_000, .output_tokens = 100 }, .context_tokens = 0, .model = "fake/small" } });
    try h.event(.{ .compacted = .{ .before = 2_000, .after = 500, .model = "fake/small", .fallback = null } });
    try h.event(.{ .usage = .{ .record = .{ .input_tokens = 900, .output_tokens = 100 }, .context_tokens = 1_000 } });
    h.now += 12_000;
    try h.app.turnEnded(.{ .status = .done }, h.now);
    // Dim, as cx's other lines about a turn.
    const last = h.app.finished.items[h.app.finished.items.len - 1];
    try std.testing.expect(last.spans[0].style.fg == .gray);
    _ = try h.screen();
    try std.testing.expect(std.mem.endsWith(u8, h.transcript.items, "\ndone in 12 s · 5 tools · 2 files changed +6 \u{2212}1 · 3.1k tokens\n"));
    try std.testing.expect(h.app.turn == null);
}

test "LA R8: quitting in the middle of a turn that changed files frees the turn" {
    var h = Harness.init();
    defer h.deinit();
    try h.app.loaded("fake/m", h.now);
    try h.typed("go\r");
    try h.sent("go");
    try h.event(.{ .tool_end = .{ .id = "e1", .handle = null, .card = .{ .name = "edit", .arg = "a.zig", .status = .ok, .elapsed_ms = 1, .content = "", .change = .{ .added = 2, .paths = &.{ "a.zig", "b.zig" } } } } });
    try std.testing.expectEqual(@as(u32, 2), h.app.turn.?.paths.count());
    // `Harness.deinit` is App.deinit with the turn still open: the testing allocator finds a leak.
}

test "LA R8: a /compact turn starts a turn, counts its usage, and ends it" {
    var h = Harness.init();
    defer h.deinit();
    try h.app.loaded("fake/m", h.now);
    try h.typed("/compact\r");
    std.testing.allocator.free(h.action().?.compact);
    try std.testing.expect(h.app.turn != null);
    try h.event(.{ .usage = .{ .record = .{ .input_tokens = 900, .output_tokens = 100 }, .context_tokens = 0, .model = "fake/small" } });
    try std.testing.expectEqual(@as(u64, 1_000), h.app.turn.?.tokens);
    try h.event(.{ .compacted = .{ .before = 2_000, .after = 500, .model = "fake/small", .fallback = null } });
    h.now += 3_000;
    try h.app.turnEnded(.{ .status = .done }, h.now);
    try std.testing.expect(h.app.turn == null);
    _ = try h.screen();
    // No tool ran: no last line.
    try std.testing.expect(std.mem.indexOf(u8, h.transcript.items, "done in") == null);
}
