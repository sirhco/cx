//! Tests of permission prompts with a terminal, and with a turn that asks.
const std = @import("std");
const shared = @import("../shared/shared.zig");
const permissions = @import("../permissions/permissions.zig");
const app_mod = @import("app.zig");
const bridge = @import("bridge.zig");
const prompt_mod = @import("prompt.zig");
const run = @import("run.zig");
const written = @import("written.zig");
const TestUi = @import("test_ui.zig").TestUi;
const untilInput = @import("test_ui.zig").untilInput;
const Prompt = prompt_mod.Prompt;
const Row = @import("wrap.zig").Row;
const Ui = run.Ui;
const guard_ms = prompt_mod.guard_ms;
const quiet_ms = prompt_mod.quiet_ms;
const hold_ms = run.hold_ms;
const paste_stall_ms = run.paste_stall_ms;
const lines = prompt_mod.lines;
const said = prompt_mod.said;
const unwrapped = prompt_mod.unwrapped;

/// What the bridge would bring.
fn ask(ui: *Ui, what: bridge.What) !void {
    var item: bridge.Item = .{ .arena = .init(std.testing.allocator), .what = what };
    defer item.deinit();
    ui.app.phase = .running;
    try ui.app.report(&item, ui.now());
}

const may_run: bridge.What = .{ .permission = .{ .seq = 1, .call = .{ .id = "1", .name = "shell", .args_json = "{\"command\":\"ls\"}" }, .preview = null } };

test "R3, R10: an Enter that waits already at the loop's first look sends: no answer came before it" {
    const t = try TestUi.init("");
    defer t.deinit();
    const ui = &t.ui;
    ui.app.phase = .loading; // so that it is queued and starts no turn
    defer ui.app.phase = .idle;
    try t.pty.write("early\r");
    try untilInput(ui);
    try std.testing.expect((try ui.wait(0)).input);
    try ui.readInput(ui.now(), ui.typed_from);
    try std.testing.expectEqualStrings("early", ui.app.queued orelse "");
    try std.testing.expectEqualStrings("", ui.app.editor.text.items);
}

test "R15: what was typed by the time the prompt is on the terminal is read at once, for the draft" {
    const t = try TestUi.init("");
    defer t.deinit();
    const ui = &t.ui;
    try ask(ui, may_run);
    try t.pty.write("y\x1b]y"); // the second one waits for more
    try untilInput(ui);
    try ui.paint();
    try std.testing.expect(ui.recheck); // or an Esc in it would wait for the next input
    // However long it takes until the loop goes on.
    const back = guard_ms + 100;
    ui.held_at -= back;
    ui.held_from -= back;
    ui.app.prompt.?.shown_at.? -= back;
    ui.app.prompt.?.legible_at.? -= back;
    ui.app.prompt.?.early_at -= back;
    ui.app.typed_from -= back;
    try ui.flushKeys();
    try std.testing.expectEqualStrings("y", ui.app.editor.text.items);
    try ui.release(false);
    try std.testing.expectEqualStrings("yy", ui.app.editor.text.items);
    try std.testing.expectEqual(@as(usize, 0), ui.app.actions.items.len);
    ui.app.phase = .idle;
}

test "R15: a key that waited while the loop was busy does not answer; one that came while it waited does" {
    const t = try TestUi.init("");
    defer t.deinit();
    const ui = &t.ui;
    try ask(ui, may_run);
    try ui.paint();
    try t.pty.write("y"); // 0 ms after the prompt, and read long after it
    try untilInput(ui);
    try std.testing.io.sleep(.fromMilliseconds(guard_ms + 50), .awake);
    try std.testing.expect((try ui.wait(0)).input);
    try ui.readInput(ui.now(), ui.typed_from);
    try t.piece("\r", ui.now()); // this one did not wait
    try ui.release(false);
    try std.testing.expectEqual(@as(usize, 0), ui.app.actions.items.len);
    try std.testing.expectEqualStrings("y", ui.app.editor.text.items);

    try std.testing.expect(!(try ui.wait(quiet_ms + 50)).input);
    try t.pty.write("y");
    try untilInput(ui);
    try std.testing.expect((try ui.wait(0)).input);
    try ui.readInput(ui.now(), ui.typed_from);
    try ui.release(false);
    try std.testing.expect(ui.app.actions.items[0].answer.answer == .allow);
    ui.app.phase = .idle;
}

test "R11, R15: an Esc right behind the answer takes it back, any other sequence does not" {
    const t = try TestUi.init("");
    defer t.deinit();
    const ui = &t.ui;
    for ([_]bool{ true, false }) |esc| {
        ui.app.stopping = null;
        try ask(ui, may_run);
        try ui.paint();
        const at = ui.now() + @as(i64, if (esc) guard_ms else guard_ms + 2 * quiet_ms);
        try t.typed("y\x1b", at);
        try ui.releaseAfter(at + hold_ms);
        try ui.act(); // the loop goes on before it is clear what the `ESC` is
        try std.testing.expectEqual(@as(usize, 1), ui.app.actions.items.len);
        if (esc) try ui.flushKeys() else try t.typed("[C", at);
        try std.testing.expectEqual(@as(usize, 1), ui.app.actions.items.len);
        try std.testing.expect(ui.app.actions.items[0] == @as(std.meta.Tag(app_mod.Action), if (esc) .cancel else .answer));
        try ui.act();
        try std.testing.expectEqual(@as(usize, 0), ui.app.actions.items.len);
    }
    ui.app.phase = .idle;
}

test "R16, R25: a paste that stalls at a question and is ended by Ctrl-C answers nothing and is not lost" {
    const t = try TestUi.init("");
    defer t.deinit();
    const ui = &t.ui;
    const which: bridge.What = .{ .question = .{ .seq = 1, .text = "Which?", .options = &.{ "red", "blue" } } };
    for ([_]bool{ false, true }) |closes| {
        try ask(ui, which);
        try ui.paint();
        const at = ui.now() + 1000;
        try t.typed("\x1b[200~2", at);
        ui.notePaste(at + paste_stall_ms);
        _ = try t.written();
        try ui.paint();
        try std.testing.expect(std.mem.indexOf(u8, try t.written(), "press Ctrl-C to end it") != null);
        if (closes) try ui.app.turnEnded(.{ .status = .failed }, at); // the question has gone
        try t.typed("\x03", at + paste_stall_ms);
        try std.testing.expect(!ui.decoder.pasting());
        try std.testing.expectEqual(null, ui.app.stopping);
        try std.testing.expectEqual(@as(usize, 0), ui.app.actions.items.len);
        if (closes) {
            try std.testing.expectEqualStrings("2", ui.app.editor.text.items);
        } else {
            ui.notePaste(at + paste_stall_ms);
            try ui.paint();
            try std.testing.expect(std.mem.indexOf(u8, try t.written(), "❯ 2. ") != null);
            try t.typed("\r", at + paste_stall_ms + 1); // the user sends it
            try std.testing.expectEqualStrings("blue", ui.app.actions.items[0].answer.answer.text);
            try ui.act();
        }
    }
    ui.app.phase = .idle;
}

// With a real turn.

/// A turn whose first call has its prompt on the screen.
const Turn = struct {
    t: *TestUi,
    /// When the next key is typed: each one long after the last.
    at: i64,

    fn start(script: []const u8) !Turn {
        const t = try TestUi.init(script);
        errdefer t.deinit();
        return begin(t);
    }
    fn begin(t: *TestUi) !Turn {
        var r: Turn = .{ .t = t, .at = t.ui.now() };
        try r.press("go\r");
        for (0..10_000) |_| {
            try t.ui.drain();
            if (t.ui.app.prompt != null) {
                try r.paint();
                return r;
            }
            try std.testing.io.sleep(.fromMilliseconds(1), .awake);
        }
        return error.NothingAsked;
    }
    fn press(r: *Turn, k: []const u8) !void {
        r.at += 5000;
        try r.t.typed(k, r.at);
        try r.t.ui.flushKeys();
        try r.t.ui.act();
        try r.paint();
    }
    fn paint(r: *Turn) !void {
        try r.t.ui.paint();
        _ = try r.t.written(); // a terminal that nobody reads takes no more
    }
    fn rows(r: *Turn) ![]const Row {
        return (try r.t.ui.app.frame(r.t.arena.allocator(), r.t.ui.now())).rows;
    }
    /// Waits for the end. All that the transcript got since the last frame.
    fn end(r: *Turn) ![]const u8 {
        for (0..10_000) |_| {
            try r.t.ui.drain();
            if (r.t.ui.turn == null) return unwrapped(r.t.arena.allocator(), try lines(r.t.arena.allocator(), r.t.ui.app.finished.items));
            try std.testing.expect(r.t.ui.app.prompt == null);
            try std.testing.io.sleep(.fromMilliseconds(1), .awake);
        }
        return error.TurnNeverEnded;
    }
    fn has(r: *Turn, name: []const u8) bool {
        r.t.tmp.dir.access(std.testing.io, name, .{}) catch return false;
        return true;
    }
    fn policy(r: *Turn) !permissions.decide.Policy {
        return r.t.ui.rt.?.permissions.policy(r.t.arena.allocator());
    }
};

const touch_made = "{\"tool_calls\":[{\"name\":\"shell\",\"args\":{\"command\":\"touch made\"}}]}\n{\"text\":\"ok\"}\n";

test "R14, R15, R16, R17: what the second step says is what is stored" {
    const io = std.testing.io;
    const Case = struct { tool: []const u8, args: []const u8, want: []const u8, project: bool = true };
    for ([_]Case{
        .{ .tool = "shell", .args = "{\"command\":\"touch made 'x y'\"}", .want = "touch …" },
        .{ .tool = "shell", .args = "{\"command\":\"mkfifo 'a b' '…'\"}", .want = "mkfifo 'a b' '…'" },
        .{ .tool = "read", .args = "{\"path\":\"../everything in/f\"}", .want = "read everything in '@/everything in'" },
        .{ .tool = "write", .args = "{\"path\":\"../everything in/new\",\"content\":\"x\"}", .want = "edit everything in '@/everything in'" },
        .{ .tool = "web_fetch", .args = "{\"url\":\"http://LOCALHOST.:1/x\"}", .want = "web pages of localhost:1" },
        .{ .tool = "write", .args = "{\"path\":\"new\",\"content\":\"x\"}", .want = "all edits in this project", .project = false },
    }) |c| for ([_][]const u8{ "a", "p" }) |k| {
        errdefer std.debug.print("{s} {s}\n", .{ k, c.want });
        const t = try TestUi.init("");
        defer t.deinit();
        const a = t.arena.allocator();
        try t.tmp.dir.createDirPath(io, "everything in");
        try t.tmp.dir.writeFile(io, .{ .sub_path = "everything in/f", .data = "x\n" });
        try t.tmp.dir.writeFile(io, .{ .sub_path = "script.jsonl", .data = try std.fmt.allocPrint(a, "{{\"tool_calls\":[{{\"name\":\"{s}\",\"args\":{s}}}]}}\n{{\"text\":\"ok\"}}\n", .{ c.tool, c.args }) });
        var r = try Turn.begin(t);
        const base = try t.tmp.dir.realPathFileAlloc(io, ".", a);
        const want = try std.mem.replaceOwned(u8, a, c.want, "@", base);
        try r.press(k);
        if (k[0] == 'p' and !c.project) {
            try std.testing.expect(t.ui.app.prompt.?.step == .ask);
            continue;
        }
        const shown = try said(a, try r.rows());
        try std.testing.expectEqualStrings(want, shown);
        const before = try r.policy();
        try std.testing.expect(before.session_approvals.len == 0 and before.project_approvals.len == 0);
        try r.press("y");
        try std.testing.expect(std.mem.indexOf(u8, try r.end(), "not remembered") == null);
        const after = try r.policy();
        const lists = if (k[0] == 'a') .{ after.session_approvals, after.project_approvals } else .{ after.project_approvals, after.session_approvals };
        try std.testing.expect(lists[0].len == 1 and lists[1].len == 0);
        try std.testing.expectEqualStrings(shown, try written.oneWay(a, try permissions.suggest.text(a, lists[0][0])));
        // For a project also in the file, word for word.
        if (k[0] == 'a') try std.testing.expect(!r.has("home/permissions.json")) else {
            const list = try t.ui.rt.?.permissions.store.load(a);
            try std.testing.expect(list.len == 1 and list[0].eql(lists[0][0]));
        }
    };
}

test "R14: what changes while the prompt is open changes nothing about what it stores" {
    var r = try Turn.start(touch_made);
    defer r.t.deinit();
    const state = &r.t.ui.rt.?.permissions;
    const a = r.t.arena.allocator();
    try r.press("\x1b[Z");
    try std.testing.expect(state.getMode() == .ask);
    try r.press("p");
    try r.press("\x1b[Z");
    try std.testing.expect(state.getMode() == .ask);
    state.setMode(.auto);
    // Another cx stores the same one, and one more.
    _ = try state.store.change(a, .{ .add = .{ .command = .{ .words = &.{"touch"}, .start = true } } });
    _ = try state.store.change(a, .{ .add = .{ .site = "b.com" } });
    try state.remember(.session, .edits);
    try std.testing.expectEqualStrings("touch …", try said(a, try r.rows()));
    try std.testing.expect(!r.has("repo/made"));
    try r.press("y");
    _ = try r.end();
    try std.testing.expect(r.has("repo/made"));
    const after = try r.policy();
    try std.testing.expect(after.session_approvals.len == 1 and after.session_approvals[0] == .edits);
    try std.testing.expectEqual(@as(usize, 2), after.project_approvals.len);
    var n: usize = 0;
    for (after.project_approvals) |x| n += @intFromBool(x.eql(.{ .command = .{ .words = &.{"touch"}, .start = true } }));
    try std.testing.expectEqual(@as(usize, 1), n);
}

test "R18: when an approval cannot be stored, the call runs and the UI says so" {
    var r = try Turn.start(touch_made);
    defer r.t.deinit();
    const io = std.testing.io;
    try r.t.tmp.dir.writeFile(io, .{ .sub_path = "home/permissions.json", .data = "{broken" });
    try r.press("p");
    try r.press("y");
    const s = try r.end();
    errdefer std.debug.print("{s}\n", .{s});
    try std.testing.expect(std.mem.indexOf(u8, s, "not remembered: permissions.json cannot be read; correct or delete it") != null);
    try std.testing.expect(r.has("repo/made"));
    try std.testing.expectEqualStrings("{broken", try r.t.tmp.dir.readFileAlloc(io, "home/permissions.json", r.t.arena.allocator(), .limited(100)));
}

test "R18: while another cx holds the lock the UI takes keys, and then the call runs" {
    var r = try Turn.start(touch_made);
    defer r.t.deinit();
    const io = std.testing.io;
    const lock = try r.t.tmp.dir.createFile(io, "home/permissions.lock", .{ .truncate = false });
    defer lock.close(io);
    try std.testing.expect(try lock.tryLock(io, .exclusive));
    try r.press("p");
    try r.press("y");
    try r.press("still here");
    const s = try lines(r.t.arena.allocator(), try r.rows());
    try std.testing.expect(std.mem.indexOf(u8, s, "> still here") != null);
    // It was typed while the turn waited.
    try r.t.ui.drain();
    try std.testing.expect(r.t.ui.turn != null and !r.has("repo/made"));
    const ended = try r.end();
    errdefer std.debug.print("{s}\n", .{ended});
    try std.testing.expect(std.mem.indexOf(u8, ended, "not remembered: another cx is using permissions.json ") != null);
    try std.testing.expect(r.has("repo/made"));
    try std.testing.expectEqual(@as(usize, 0), (try r.policy()).project_approvals.len);
}

test "R18: after a cancel nothing is stored, also while another cx holds the lock" {
    for ([_][]const u8{ "\x1b", "\x03" }) |stop| {
        var r = try Turn.start(touch_made);
        defer r.t.deinit();
        const io = std.testing.io;
        const lock = try r.t.tmp.dir.createFile(io, "home/permissions.lock", .{ .truncate = false });
        var open = true;
        defer if (open) lock.close(io);
        try std.testing.expect(try lock.tryLock(io, .exclusive));
        try r.press("p");
        try r.press("y");
        try io.sleep(.fromMilliseconds(100), .awake); // the turn waits for the lock
        const began = r.t.ui.now();
        try r.press(stop);
        lock.close(io);
        open = false;
        const ended = try r.end();
        errdefer std.debug.print("{s}\n", .{ended});
        try std.testing.expect(r.t.ui.now() - began < 900);
        try std.testing.expect(std.mem.indexOf(u8, ended, "cancelled ") != null and std.mem.indexOf(u8, ended, "remembered") == null);
        try std.testing.expect(!r.has("repo/made") and !r.has("home/permissions.json"));
        try std.testing.expectEqual(@as(usize, 0), (try r.policy()).project_approvals.len);
    }
}

test "R14, R15: a y and the rest of a word or line that comes right after it are text in either step" {
    for ([_]@FieldType(Prompt, "step"){ .ask, .session, .project }) |step| {
        var r = try Turn.start(touch_made);
        defer r.t.deinit();
        const app = &r.t.ui.app;
        if (step != .ask) try r.press(if (step == .session) "a" else "p");
        for ([_][]const []const u8{ &.{ "y", "es" }, &.{ "y", "\rrest" }, &.{ "y\r", "rest" }, &.{ "y", "\r", "rest" }, &.{ "y\n", "y" }, &.{ "y", "\xc3", "\xa9" }, &.{ "pa", "y" }, &.{ "\x1b]y", "es" } }) |parts| for ([_]i64{ 2, 30, hold_ms - 1 }) |gap| {
            errdefer std.debug.print("{t}: {s} … after {d} ms\n", .{ step, parts[0], gap });
            app.editor.clear();
            r.at += 5000;
            const began = r.at;
            for (parts) |x| {
                try r.t.piece(x, r.at);
                // The loop goes on meanwhile, and paints.
                try r.t.ui.releaseAfter(@min(r.at + gap, began + hold_ms) - 1);
                try r.t.ui.act();
                try r.paint();
                r.at += if (parts.len > 2) @divTrunc(gap, 2) else gap;
            }
            if (r.t.ui.decoder.escPending()) try r.t.ui.flushKeys();
            try r.t.ui.releaseAfter(r.at + 5000);
            try r.t.ui.act();
            try std.testing.expectEqual(step, app.prompt.?.step);
            var want: std.ArrayList(u8) = .empty;
            for (parts) |x| for (x) |b| if (b >= 0x20 and b != ']') try want.append(r.t.arena.allocator(), b);
            try std.testing.expectEqualStrings(want.items, app.editor.text.items);
        };
        // Alone, or with Enter, it is an answer 50 ms later.
        r.at += 5000;
        try r.t.piece("y\r", r.at);
        try r.t.ui.releaseAfter(r.at + hold_ms - 1);
        try std.testing.expect(app.prompt != null);
        try r.t.ui.releaseAfter(r.at + hold_ms);
        try std.testing.expect(app.prompt == null);
        try r.t.ui.act();
        _ = try r.end();
        try std.testing.expect(r.has("repo/made"));
    }
}

test "R15: what comes while cx looks whether a y was held long enough belongs to the y" {
    const t = try TestUi.init("");
    defer t.deinit();
    const ui = &t.ui;
    // A clock on which the time is up, and the rest of the word comes right after every look at it.
    const Clock = struct {
        var of: *TestUi = undefined;
        var real: std.Io = undefined;
        var at: i64 = 0;
        var rest: []const u8 = "";

        fn now(_: ?*anyopaque, _: std.Io.Clock) std.Io.Timestamp {
            of.pty.write(rest) catch @panic("the terminal takes nothing");
            if (rest.len > 0) while (!of.ui.tty.hasInput()) real.sleep(.fromMilliseconds(1), .awake) catch {};
            rest = "";
            return .fromNanoseconds(@as(i96, at) * std.time.ns_per_ms);
        }
    };
    try ask(ui, may_run);
    try ui.paint();
    const at = ui.now() + guard_ms + 2 * quiet_ms;
    Clock.of = t;
    Clock.real = ui.o.io;
    var vtable = ui.o.io.vtable.*;
    vtable.now = Clock.now;
    for ([_]i64{ at, at + 5000 }, [_][]const u8{ "es", "" }) |typed_at, rest| {
        try t.piece("y", typed_at);
        Clock.at = typed_at + hold_ms;
        Clock.rest = rest;
        {
            ui.o.io.vtable = &vtable;
            defer ui.o.io = Clock.real;
            try std.testing.expectEqual(rest.len == 0, try ui.releaseHeld());
        }
        if (rest.len == 0) break;
        try ui.readInput(Clock.at, Clock.at);
        try std.testing.expectEqualStrings("yes", ui.app.editor.text.items);
        try std.testing.expectEqual(@as(usize, 0), ui.app.actions.items.len);
    }
    // Alone it is an answer.
    try std.testing.expect(ui.app.actions.items[0].answer.answer == .allow);
    ui.app.phase = .idle;
}

test "R11, R15: Esc and Ctrl-C count while a y waits for the rest of a word" {
    for ([_][]const u8{ "\x1b", "\x03" }) |stop| for ([_]bool{ false, true }) |late| {
        var r = try Turn.start(touch_made);
        defer r.t.deinit();
        const ui = &r.t.ui;
        r.at += 5000;
        try r.t.piece("y", r.at);
        try r.t.piece(stop, r.at + 10);
        // The `y` may have waited long enough before it is clear what the `ESC` is.
        if (late) try ui.releaseAfter(r.at + hold_ms);
        try ui.act();
        if (ui.decoder.escPending()) try ui.flushKeys();
        try ui.act();
        try std.testing.expect(ui.cancelled_at != null);
        _ = try r.end();
        try std.testing.expect(!r.has("repo/made"));
    };
}

test "R14: a y in what looked like the start of a reply answers only when nothing follows" {
    var r = try Turn.start(touch_made);
    defer r.t.deinit();
    // `flushKeys` has the real time: all of this was long ago.
    const app = &r.t.ui.app;
    app.text_at -= 100_000;
    app.prompt.?.shown_at.? -= 100_000;
    app.prompt.?.legible_at.? -= 100_000;
    try r.t.piece("\x1b]yes", r.t.ui.now());
    try r.t.ui.flushKeys();
    try r.t.ui.release(false);
    try r.t.ui.act();
    try std.testing.expect(r.t.ui.app.prompt.?.step == .ask);
    try std.testing.expectEqualStrings("yes", r.t.ui.app.editor.text.items);
}

test "R14: text that the terminal sends in one piece answers nothing in either step" {
    var r = try Turn.start(touch_made);
    defer r.t.deinit();
    const app = &r.t.ui.app;
    for ([_]@FieldType(Prompt, "step"){ .ask, .project }) |step| {
        if (step == .project) try r.press("p");
        for ([_][]const u8{ "yes", "pay", "any", "now", "\x1b[200~y\x1b[201~" }) |text| {
            try r.press(text);
            try std.testing.expectEqual(step, app.prompt.?.step);
        }
    }
    try std.testing.expectEqualStrings(shared.text.repeat("yespayanynowy", 2), app.editor.text.items);
    try r.press("y");
    _ = try r.end();
    try std.testing.expect(r.has("repo/made"));
}
