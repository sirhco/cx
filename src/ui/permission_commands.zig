//! `/mode` and `/permissions`: what their lists and texts say.
const std = @import("std");
const permissions = @import("../permissions/permissions.zig");
const picker = @import("picker.zig");
const style = @import("style.zig");
const width_mod = @import("width.zig");
const wrap_mod = @import("wrap.zig");
const written = @import("written.zig");
const Approval = permissions.Approval;
const Mode = permissions.Mode;

pub const unknown_mode_text = "the modes are ask, accept-edits, auto and full-access";

/// One approval that can be removed.
pub const Entry = struct { scope: permissions.Scope, approval: Approval };

/// An entry with all its memory.
pub const Forget = struct {
    arena: std.heap.ArenaAllocator,
    entry: Entry,

    pub fn init(gpa: std.mem.Allocator, e: Entry) !Forget {
        var arena = std.heap.ArenaAllocator.init(gpa);
        errdefer arena.deinit();
        const own = try e.approval.dupe(arena.allocator());
        return .{ .arena = arena, .entry = .{ .scope = e.scope, .approval = own } };
    }
    pub fn deinit(f: Forget) void {
        f.arena.deinit();
    }
};

const all_runs = "also what is dangerous; rules count";

/// In the order of `Mode`.
pub fn modeItems(arena: std.mem.Allocator, now: Mode) ![]const picker.Item {
    const out = try arena.alloc(picker.Item, Mode.names.len);
    for (out, 0..) |*o, i| {
        const m: Mode = @fromBackingInt(@intCast(i));
        const what = switch (m) {
            .ask => "asks before edits, commands and web pages",
            .accept_edits => "edits in the project run",
            .auto => "also commands that only read",
            .full_access => all_runs,
        };
        o.* = .{ .label = m.name(), .detail = if (m == now) try std.mem.concat(arena, u8, &.{ what, " (now)" }) else what };
    }
    return out;
}

/// The first one changes nothing.
pub const confirm_items = [_]picker.Item{
    .{ .label = "no, go back" },
    .{ .label = "yes, full-access", .detail = all_runs },
};

pub fn entries(arena: std.mem.Allocator, p: permissions.decide.Policy) ![]const Entry {
    var out: std.ArrayList(Entry) = .empty;
    for (p.session_approvals) |a| try out.append(arena, .{ .scope = .session, .approval = a });
    for (p.project_approvals) |a| try out.append(arena, .{ .scope = .project, .approval = a });
    return out.items;
}

/// One that keeps all, then the entries. The scope comes first, so that it is never cut off.
pub fn entryItems(arena: std.mem.Allocator, list: []const Entry) ![]const picker.Item {
    const out = try arena.alloc(picker.Item, list.len + 1);
    out[0] = .{ .label = "keep all" };
    for (list, out[1..]) |e, *o| o.* = .{
        .lead = if (e.scope == .session) "this session · " else "this project · ",
        .label = try written.oneWay(arena, try permissions.suggest.text(arena, e.approval)),
        .both_ends = true,
    };
    return out;
}

/// For a message, so a long one is cut.
pub fn entryText(arena: std.mem.Allocator, e: Entry) ![]const u8 {
    return std.fmt.allocPrint(arena, "{s} ({s})", .{ try picker.shorten(arena, try written.oneWay(arena, try permissions.suggest.text(arena, e.approval)), 120), scopeText(e.scope) });
}

fn scopeText(s: permissions.Scope) []const u8 {
    return if (s == .session) "this session" else "this project";
}

/// Whether the file can be read and has it. After an approval could not be removed, which `State`
/// forgets all the same.
pub fn isStored(gpa: std.mem.Allocator, state: *const permissions.State, a: Approval) !bool {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const list = state.store.load(arena.allocator()) catch |e| return if (e == error.Canceled) e else false;
    for (list) |x| if (x.eql(a)) return true;
    return false;
}

/// Most entries of each list in `text`.
const max_listed = 50;
const indent: []const style.Span = &.{.{ .text = "    " }};

/// `text` laid out: at most two rows for an entry, the second one indented, so that nothing in
/// an entry starts a row like a line of cx. In less than 40 columns it can be more.
pub fn rows(arena: std.mem.Allocator, p: permissions.decide.Policy, width: usize) ![]const wrap_mod.Row {
    var out: std.ArrayList(wrap_mod.Row) = .empty;
    var lines = std.mem.splitScalar(u8, try text(arena, p, width), '\n');
    while (lines.next()) |l| try out.appendSlice(arena, try wrap_mod.wrap(arena, &.{.{ .text = l }}, .{ .width = width, .rest = indent, .mode = .exact }));
    return out.items;
}

/// The mode, the approvals and the rules with their files, one line each, for rows of `width`.
fn text(arena: std.mem.Allocator, p: permissions.decide.Policy, width: usize) ![]const u8 {
    const row = @max(width, 39);
    // Of the second row the indent is taken, and a wide character can leave a column free at the end of the first.
    const room = 2 * row - 4 - 1;
    var out: std.ArrayList(u8) = .empty;
    try out.print(arena, "mode: {s}", .{p.mode.name()});
    for ([_][]const Approval{ p.session_approvals, p.project_approvals }, [_][]const u8{ "allowed in this session", "allowed in this project" }) |list, title| {
        try out.print(arena, "\n{s}:{s}", .{ title, if (list.len == 0) " nothing" else "" });
        for (list[0..@min(list.len, max_listed)]) |a| {
            try out.print(arena, "\n  {s}", .{try picker.shorten(arena, try written.oneWay(arena, try permissions.suggest.text(arena, a)), room - 2)});
        }
        if (list.len > max_listed) try out.print(arena, "\n  and {d} more, in the list below", .{list.len - max_listed});
    }
    for ([_][]const permissions.Rule{ p.user_rules, p.project_rules }, [_][]const u8{ "rules of your config", "rules of this project's config" }) |list, title| {
        try out.print(arena, "\n{s}:{s}", .{ title, if (list.len == 0) " none" else "" });
        for (list[0..@min(list.len, max_listed)]) |r| {
            const tool = if (r.tool == .any) "*" else @tagName(r.tool);
            const source = if (r.source.len == 0) "" else try std.fmt.allocPrint(arena, "  ({s})", .{try picker.shorten(arena, try line(arena, r.source), row * 3 / 4)});
            if (r.unclear) {
                try out.print(arena, "\n  {s}: not understood, so cx asks{s}", .{ tool, source });
                continue;
            }
            const start = try std.fmt.allocPrint(arena, "  {t} {s}: ", .{ r.action, tool });
            const pattern = if (r.pattern) |x| try line(arena, x) else "everything";
            try out.print(arena, "\n{s}{s}{s}", .{ start, try picker.shorten(arena, pattern, room - start.len - width_mod.columns(source)), source });
        }
        if (list.len > max_listed) try out.print(arena, "\n  and {d} more", .{list.len - max_listed});
    }
    return out.items;
}

/// What a config holds, with all that a terminal would not show written out. With
/// line breaks or tabs in it, it is quoted.
fn line(arena: std.mem.Allocator, bytes: []const u8) ![]const u8 {
    return if (std.mem.indexOfAny(u8, bytes, "\n\t") != null) written.name(arena, bytes) else written.text(arena, bytes);
}

// ---------------------------------------------------------------- tests

const Harness = @import("test_ui.zig").Harness;
const TestUi = @import("test_ui.zig").TestUi;
const expect = std.testing.expect;

fn modeSet(h: *Harness, want: Mode) !void {
    try std.testing.expectEqual(want, (h.action() orelse return error.NoModeSet).set_mode);
    try std.testing.expectEqual(want, h.app.mode.?);
}

test "R4, R5: Shift-Tab, /mode and the footer" {
    var h = Harness.init();
    defer h.deinit();
    const shift_tab = "\x1b[Z";
    try h.typed(shift_tab);
    try expect(h.action() == null);
    try h.has("loading… · context");
    try h.app.loaded("fake/m", h.now);
    for ([_]Mode{ .accept_edits, .auto, .ask }) |m| {
        try h.typed(shift_tab);
        try modeSet(&h, m);
        try h.has(try std.fmt.allocPrint(h.arena.allocator(), "fake/m · {s} · context", .{m.name()}));
    }
    try h.typed("/mode auto\r");
    try modeSet(&h, .auto);
    try h.typed("/mode nope\r");
    try h.has(unknown_mode_text);
    try h.typed("\x03/mode full-access\r");
    try expect(h.action() == null);
    try h.has("Run everything without asking?");
    try h.typed(shift_tab); // not while a list is open
    try expect(h.action() == null);
    _ = try h.screen();
    try h.typed("\r"); // "no" is the first one
    try expect(h.action() == null and h.app.list == null);
    // The same through the list.
    try h.typed("/mode\r");
    try h.has("also commands that only read (now)");
    for (0..3) |_| try h.typed("\x1b[B");
    _ = try h.screen();
    try h.typed("\r");
    try expect(h.action() == null);
    try h.has("Run everything without asking?");
    try h.typed("\x1b[B");
    _ = try h.screen();
    try h.typed("\r");
    try modeSet(&h, .full_access);
    try h.has("fake/m · full-access · ");
    try h.typed(shift_tab);
    try modeSet(&h, .ask);
    // In a running turn, but not while it asks something.
    try h.typed("go\r");
    try h.sent("go");
    try h.typed(shift_tab);
    try modeSet(&h, .accept_edits);
    try h.event(.{ .permission = .{ .seq = 1, .call = .{ .id = "1", .name = "shell", .args_json = "{\"command\":\"ls\"}" }, .preview = null } });
    try h.has("Allow shell?");
    h.now += 1000;
    try h.typed(shift_tab);
    try expect(h.action() == null);
}

test "R20: /permissions lists everything, and removes an approval" {
    const t = try TestUi.init("{\"text\":\"ok\"}\n");
    defer t.deinit();
    const ui = &t.ui;
    const state = &ui.rt.?.permissions;
    state.user_rules = &.{.{ .tool = .shell, .pattern = "git push *", .action = .deny, .source = "/h/config.jsonc" }};
    state.project_rules = &.{.{ .tool = .any, .action = .deny, .unclear = true, .source = "cx.jsonc" }};
    try state.remember(.session, .edits);
    try state.remember(.project, .{ .command = .{ .words = &.{ "zig", "build" }, .start = true } });
    try t.typed("/permissions\r", 0);
    try ui.act();
    try ui.paint();
    const s = try t.written();
    for ([_][]const u8{
        "mode: ask",
        "all edits in this project",
        "zig build …",
        "deny shell: git push *  (/h/config.jsonc)",
        "*: not understood, so cx asks  (cx.jsonc)",
        "Remove an approval",
    }) |want| expect(std.mem.indexOf(u8, s, want) != null) catch |e| {
        std.debug.print("missing: {s}\n{s}\n", .{ want, s });
        return e;
    };
    for (0..2) |_| try t.typed("\x1b[B", 0);
    try ui.paint();
    try t.typed("\r", 0);
    try ui.act();
    try ui.paint();
    try contains(try t.written(), "removed: zig build … (this project)");
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const p = try state.policy(arena.allocator());
    try std.testing.expectEqual(@as(usize, 0), p.project_approvals.len);
    try std.testing.expectEqual(@as(usize, 1), p.session_approvals.len);
    // `/clear` ends the session's approvals and keeps the mode.
    state.setMode(.auto);
    try t.typed("/clear\r", 0);
    try ui.act();
    const after = try state.policy(arena.allocator());
    try expect(after.session_approvals.len == 0 and after.mode == .auto);
}

const back_tab = "\x1b[Z";
const down = "\x1b[B";

/// Everything of `app` so far: the transcript, then the screen.
fn all(h: *Harness) ![]const u8 {
    const screen = try h.screen();
    return std.mem.concat(h.arena.allocator(), u8, &.{ h.transcript.items, screen });
}

fn contains(s: []const u8, want: []const u8) !void {
    if (std.mem.indexOf(u8, s, want) != null) return;
    std.debug.print("missing: {s}\n{s}\n", .{ want, s });
    return error.Missing;
}

const two_approvals: permissions.decide.Policy = .{
    .places = .{ .root = "/p", .real_root = "/p", .home = null },
    .session_approvals = &.{.{ .site = "a.com" }},
    .project_approvals = &.{.{ .site = "b.com" }},
};
const may_run: @import("bridge.zig").What = .{ .permission = .{ .seq = 7, .call = .{ .id = "1", .name = "shell", .args_json = "{\"command\":\"ls\"}" }, .preview = null } };
const which: @import("bridge.zig").What = .{ .question = .{ .seq = 8, .text = "Which?", .options = &.{ "red", "blue" } } };

/// An app with a turn that runs.
fn running() !Harness {
    var h = Harness.init();
    errdefer h.deinit();
    try h.app.loaded("fake/m", h.now);
    try h.typed("go\r");
    try h.sent("go");
    return h;
}

fn forgotten(h: *Harness, site: []const u8) !void {
    const f = (h.action() orelse return error.NothingForgotten).forget;
    defer f.deinit();
    try std.testing.expectEqualStrings(site, f.entry.approval.site);
}

test "R4: Shift-Tab chooses nothing from a list or the completion, and changes no mode there" {
    var h = Harness.init();
    defer h.deinit();
    for ([_][]const u8{ "/mode\r", "/mode full-access\r", "/permissions\r" }) |early| {
        try h.typed(early);
        try h.has("cx is still loading");
        try expect(h.action() == null and h.app.list == null and h.app.mode == null);
        try h.typed("\x15");
    }
    try h.app.loaded("fake/m", h.now);
    for ([_][]const u8{ "/mode\r", "/mode full-access\r", "" }) |open| {
        if (open.len > 0) try h.typed(open) else try h.app.showPermissions(two_approvals);
        _ = try h.screen();
        try h.typed(down);
        _ = try h.screen();
        try h.typed(back_tab);
        try expect(h.action() == null and h.app.list != null);
        try expect(h.app.mode.? == .ask);
        try h.typed("\x1b");
        try expect(h.app.list == null);
    }
    h.app.setFiles(&.{"src/main.zig"});
    try h.typed("see @ma");
    try h.has("❯ src/main.zig");
    try h.typed(back_tab);
    try expect(h.action() == null and h.app.complete.isOpen());
    try std.testing.expectEqualStrings("see @ma", h.app.editor.text.items);
    try h.typed("\x1b");
    try h.typed("\t"); // Tab alone is no such key
    try expect(h.action() == null);
    try h.typed(back_tab);
    try modeSet(&h, .accept_edits);
    // What is set already needs no second question.
    h.app.mode = .full_access;
    try h.typed("\x15/mode full-access\r");
    try modeSet(&h, .full_access);
}

test "R4: keys typed before the second question was seen do not confirm full-access" {
    var h = Harness.init();
    defer h.deinit();
    try h.app.loaded("fake/m", h.now);
    try h.typed("/mode full-access\r" ++ down ++ "\r\r\t");
    try expect(h.action() == null and h.app.mode.? == .ask);
    try h.has("❯ yes, full-access");
    try h.typed("\x1b");
    // From the list: all of it in one read, and then the second half.
    try h.typed("/mode\r" ++ down ++ down ++ down ++ "\r");
    try expect(h.action() == null);
    try h.has("❯ full-access");
    try h.typed("\r" ++ down ++ "\r\r\t");
    try expect(h.action() == null and h.app.mode.? == .ask);
    try h.has("❯ yes, full-access");
    try h.typed("\x1b");
    try expect(h.action() == null and h.app.list == null);
}

test "R5: the mode of the start is in the footer, and --mode wins over the config" {
    const config = "{\"model\":\"fake/m\",\"permission_mode\":\"accept-edits\"}";
    for ([_]?Mode{ null, .auto }, [_]Mode{ .accept_edits, .auto }) |option, want| {
        const t = try TestUi.initWith("", config, option);
        defer t.deinit();
        try std.testing.expectEqual(want, t.ui.rt.?.permissions.getMode());
        try t.ui.paint();
        const name = try std.fmt.allocPrint(t.arena.allocator(), "{s}", .{want.name()});
        try contains(try t.written(), name);
        try std.testing.expectEqual(want, t.ui.app.mode.?);
    }
}

test "R20: a prompt that opens before the list was asked for is answered first, then the list" {
    var h = try running();
    defer h.deinit();
    try h.typed("/permissions\r");
    try expect(h.action().? == .list_permissions);
    try h.event(may_run);
    try h.app.showPermissions(two_approvals);
    try h.has("Allow shell?\n  ls\ny once");
    h.now += 2000;
    // Nothing for the list that nobody can see, nor an answer.
    try h.typed("\r\t" ++ down ++ "\r" ++ back_tab);
    try expect(h.action() == null);
    h.now += 2000;
    try h.typed("y\r\t");
    const a = h.action().?.answer;
    try expect(a.seq == 7 and a.answer == .allow);
    try expect(h.action() == null);
    try h.has("❯ keep all\n  this session · web pages of a.com\n  this project · web pages of b.com\n");
    h.now += 2000;
    try h.typed(down);
    _ = try h.screen();
    try h.typed("\r");
    try forgotten(&h, "a.com");
    try expect(h.action() == null and h.app.list == null);
}

test "R20: a prompt that opens over a list takes no key that was meant for the list" {
    for ([_]@import("bridge.zig").What{ may_run, which }) |what| {
        const question = what == .question;
        var h = try running();
        defer h.deinit();
        try h.app.showPermissions(two_approvals);
        _ = try h.screen();
        h.now += 2000;
        try h.event(what);
        try h.typed(down ++ "\r"); // the screen still has the list
        try expect(h.action() == null);
        try h.has(if (question) "Which?" else "Allow shell?");
        h.now += 299;
        try h.typed("\r"); // pressed for the list
        try expect(h.action() == null and h.app.prompt.?.selected == null);
        // Closing the list does not stop the turn.
        try h.typed("\x1b");
        try expect(h.action() == null and h.app.list == null and h.app.prompt != null);
        h.now += 2000;
        try h.typed(if (question) "2\r" else "y");
        const a = h.action().?.answer;
        if (question) {
            defer std.testing.allocator.free(a.answer.text);
            try std.testing.expectEqualStrings("blue", a.answer.text);
        } else try expect(a.answer == .allow);
        // Without a list, Esc stops the turn as always, also right away.
        try h.event(what);
        try h.typed("\x1b");
        try expect(h.action().? == .cancel);
    }
    // Ctrl-C is the same, and once the user can have seen the prompt, both stop the turn.
    for ([_][]const u8{ "\x1b", "\x03" }) |key| for ([_]bool{ true, false }) |early| {
        var h = try running();
        defer h.deinit();
        try h.app.showPermissions(two_approvals);
        _ = try h.screen();
        try h.event(may_run);
        _ = try h.screen();
        if (!early) h.now += 300;
        try h.typed(key);
        try std.testing.expectEqual(early, h.action() == null);
        try std.testing.expectEqual(early, h.app.prompt != null);
        try std.testing.expectEqual(early, h.app.list == null);
    };
}

test "R20: an answer is taken back, and its Enter is not used twice, with a list behind the prompt" {
    for ([_][]const u8{ "\x1b", "\x03" }) |key| {
        var h = try running();
        defer h.deinit();
        try h.app.showPermissions(two_approvals);
        try h.event(may_run);
        _ = try h.screen();
        h.now += 2000;
        try h.typed("y");
        try h.typed(key);
        try expect(h.action().? == .cancel);
        try expect(h.action() == null);
    }
    var h = try running();
    defer h.deinit();
    try h.app.showPermissions(two_approvals);
    try h.typed(down);
    try h.event(which);
    _ = try h.screen();
    h.now += 2000;
    try h.typed("1\r");
    std.testing.allocator.free(h.action().?.answer.answer.text);
    _ = try h.screen();
    h.now += 299;
    try h.typed("\r"); // the key is still down
    try expect(h.action() == null and h.app.list != null);
    h.now += 1;
    try h.typed("\r");
    try forgotten(&h, "a.com");
}

/// A turn that asks for two edits. Returns while the first one waits, and the UI does not know it.
fn twoEdits() !*TestUi {
    const t = try TestUi.init("{\"tool_calls\":[{\"name\":\"write\",\"args\":{\"path\":\"one\",\"content\":\"1\"}}]}\n" ++
        "{\"tool_calls\":[{\"name\":\"write\",\"args\":{\"path\":\"two\",\"content\":\"2\"}}]}\n{\"text\":\"Finished.\"}\n");
    errdefer t.deinit();
    try t.typed("go\r", 0);
    try t.ui.act();
    for (0..10_000) |_| {
        if (waits(t)) return t;
        try std.testing.io.sleep(.fromMilliseconds(1), .awake);
    }
    return error.NothingAsked;
}

fn waits(t: *TestUi) bool {
    const b = &t.ui.bridge.?;
    b.mutex.lockUncancelable(std.testing.io);
    defer b.mutex.unlock(std.testing.io);
    return b.waiting != null and b.given == null;
}

fn hasFile(t: *TestUi, name: []const u8) bool {
    t.tmp.dir.access(std.testing.io, name, .{}) catch return false;
    return true;
}

test "R5: a mode chosen while a call waits for its answer is for the next call" {
    const t = try twoEdits();
    defer t.deinit();
    const ui = &t.ui;
    try t.typed("/mode full-access\r", ui.now());
    try ui.act();
    try ui.paint();
    try t.typed(down, ui.now());
    try ui.paint();
    try t.typed("\r", ui.now());
    try ui.act();
    try std.testing.expectEqual(Mode.full_access, ui.rt.?.permissions.getMode());
    _ = try t.written();
    try ui.drain();
    try ui.paint();
    try contains(try t.written(), "new file one");
    try std.testing.io.sleep(.fromMilliseconds(50), .awake);
    try expect(waits(t) and !hasFile(t, "repo/one"));
    try t.typed("n", ui.now() + 5000);
    try ui.act();
    for (0..10_000) |_| {
        try ui.drain();
        if (ui.turn == null) break;
        try std.testing.expectEqual(null, ui.app.prompt); // the second one is not asked about
        try std.testing.io.sleep(.fromMilliseconds(1), .awake);
    }
    try std.testing.expectEqual(null, ui.turn);
    try expect(!hasFile(t, "repo/one") and hasFile(t, "repo/two"));
}

test "R20: an approval that stays in its file is not called removed" {
    const io = std.testing.io;
    const repeat = @import("../shared/shared.zig").text.repeat;
    const Case = struct { data: []const u8, says: []const u8 };
    for ([_]enum { too_large, broken, canceled, good }{ .too_large, .broken, .canceled, .good }) |case| {
        const t = try TestUi.init("");
        defer t.deinit();
        const ui = &t.ui;
        const a = t.arena.allocator();
        const state = &ui.rt.?.permissions;
        for ([_][]const u8{ "a.com", "b.com" }) |s| try state.remember(.project, .{ .site = s });
        const file = "home/permissions.json";
        const before = try t.tmp.dir.readFileAlloc(io, file, a, .limited(1 << 20));
        const c: Case = switch (case) {
            // Below the limit of the file as it is, and above it as cx would write it.
            .too_large => .{
                .data = try std.mem.concat(a, u8, &.{ before[0..std.mem.lastIndexOfScalar(u8, before[0..std.mem.lastIndexOfScalar(u8, before, '}').?], '}').?], ",\"/other\":[", repeat("{\"site\":\"x\"},", 60_000), "{\"site\":\"x\"}]}}" }),
                .says = "removed until this cx ends, but it is still in permissions.json: there are too many approvals",
            },
            .broken => .{ .data = "{broken", .says = "removed until this cx ends, but permissions.json could not be changed: permissions.json cannot be read; correct or delete it" },
            .canceled, .good => .{ .data = before, .says = "removed: web pages of a.com (this project)" },
        };
        try t.tmp.dir.writeFile(io, .{ .sub_path = file, .data = c.data });
        try t.typed("/permissions\r", 0);
        try ui.act();
        try ui.paint();
        _ = try t.written();
        try t.typed(down, 0);
        try ui.paint();
        try t.typed("\r", 0);
        if (case == .canceled) {
            const Task = struct {
                var got: anyerror!void = {};
                fn run(u: @TypeOf(ui)) void {
                    std.testing.io.sleep(.fromSeconds(60), .awake) catch std.testing.io.recancel();
                    got = u.act();
                }
            };
            var task = try io.concurrent(Task.run, .{ui});
            task.cancel(io);
            try std.testing.expectError(error.Canceled, Task.got);
        } else try ui.act();
        var said: std.ArrayList(u8) = .empty;
        for (ui.app.finished.items) |r| {
            for (r.spans) |x| try said.appendSlice(a, x.text);
            if (!std.mem.endsWith(u8, said.items, " ")) try said.append(a, ' ');
        }
        const left = (try state.policy(a)).project_approvals;
        if (case == .canceled) {
            try expect(std.mem.indexOf(u8, said.items, "removed") == null);
            try std.testing.expectEqual(@as(usize, 1), left.len);
            continue;
        }
        try contains(said.items, c.says);
        try std.testing.expectEqual(@as(usize, 1), left.len);
        try std.testing.expectEqualStrings("b.com", left[0].site);
        const after = try t.tmp.dir.readFileAlloc(io, file, a, .limited(1 << 20));
        try std.testing.expectEqual(case != .good, std.mem.eql(u8, after, c.data));
    }
}

test "R20: what a config or an approval holds steers no terminal and passes for no line of cx" {
    const evil = "x\x1b[2J\u{202e}\nmode: full-access\tz";
    const shown = "x\\x1b[2J\\u{202e}\\nmode: full-access\\tz";
    const esc_only = "y\x1b[31m\u{202e}";
    var h = Harness.init();
    defer h.deinit();
    h.app.size = .{ .cols = 120, .rows = 30 };
    try h.app.loaded("fake/m", h.now);
    try h.app.showPermissions(.{
        .places = .{ .root = "/p", .real_root = "/p", .home = null },
        .user_rules = &.{.{ .tool = .shell, .pattern = evil, .action = .ask, .source = esc_only }},
        .project_rules = &.{ .{ .tool = .read, .pattern = esc_only, .action = .deny, .source = evil }, .{ .tool = .any, .action = .deny, .unclear = true, .source = evil } },
        .session_approvals = &.{ .{ .site = evil }, .{ .command = .{ .words = &.{ "zig", evil }, .start = true } } },
        .project_approvals = &.{.{ .folder = .{ .path = "/" ++ evil, .edit = true } }},
    });
    const s = try all(&h);
    for ([_][]const u8{
        "\n  ask shell: \"" ++ shown ++ "\"  (y\\x1b[31m\\u{202e})\n",
        "\n  deny read: y\\x1b[31m\\u{202e}  (\"" ++ shown ++ "\")\n",
        "\n  *: not understood, so cx asks  (\"" ++ shown ++ "\")\n",
        "\n  \"web pages of '" ++ shown ++ "'\"\n",
        "\n  \"zig '" ++ shown ++ "' …\"\n",
        "\n  this session · \"web pages of '" ++ shown ++ "'\"\n",
        "\n  this project · \"edit everything in '/" ++ shown ++ "'\"\n",
    }) |want| try contains(s, want);
    for ([_][]const u8{ "\x1b", "\u{202e}", "\t", "\nmode: full" }) |bad| try expect(std.mem.indexOf(u8, s, bad) == null);
    // Nor with the place where a long one is broken.
    const long = @import("../shared/shared.zig").text.repeat("mode: full-access ", 60);
    for (20..130) |cols| {
        h.app.resized(.{ .cols = @intCast(cols), .rows = 30 });
        h.transcript.clearRetainingCapacity();
        try h.app.showPermissions(.{ .places = two_approvals.places, .project_rules = &.{.{ .tool = .shell, .pattern = long, .action = .deny }} });
        _ = try h.screen();
        try std.testing.expectEqual(@as(usize, 1), std.mem.count(u8, h.transcript.items, "mode: ask"));
        var lines = std.mem.splitScalar(u8, h.transcript.items, '\n');
        while (lines.next()) |l| try expect(!std.mem.startsWith(u8, l, "mode: f"));
    }
}

test "R20: the text has two rows at most for an entry and says how many are left out; the list has all" {
    const repeat = @import("../shared/shared.zig").text.repeat;
    var h = Harness.init();
    defer h.deinit();
    const a = h.arena.allocator();
    try h.app.loaded("fake/m", h.now);
    const approvals = try a.alloc(Approval, 1000);
    for (approvals, 0..) |*x, i| x.* = if (i % 2 == 0)
        .{ .command = .{ .words = try a.dupe([]const u8, &.{ try std.fmt.allocPrint(a, "run{d}", .{i}), repeat("wide 日本語 words ", 200) }), .start = false } }
    else
        .{ .site = try std.fmt.allocPrint(a, "site{d}", .{i}) };
    approvals[2] = .{ .command = .{ .words = &.{"a" ++ repeat("日", 300)}, .start = false } };
    const rules = try a.alloc(permissions.Rule, permissions.max_rules);
    for (rules) |*r| r.* = .{ .tool = .shell, .pattern = repeat("p", permissions.max_pattern_bytes), .action = .allow, .source = "/a/" ++ repeat("dir/", 100) ++ "config.jsonc" };
    for ([_]u16{ 40, 41, 60, 80, 200 }) |cols| {
        h.app.resized(.{ .cols = cols, .rows = 20 });
        h.transcript.clearRetainingCapacity();
        try h.app.showPermissions(.{ .places = two_approvals.places, .session_approvals = approvals, .project_approvals = approvals, .user_rules = rules, .project_rules = rules });
        _ = try h.screen();
        const s = h.transcript.items;
        try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, s, "\n  and 950 more, in the list below\n"));
        try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, s, "\n  and 450 more\n"));
        try std.testing.expectEqual(@as(usize, 100), std.mem.count(u8, s, "\n  allow shell: p"));
        try std.testing.expectEqual(@as(usize, 50), std.mem.count(u8, s, "\n  web pages of site"));
        var n: usize = 0;
        var lines = std.mem.splitScalar(u8, s, '\n');
        while (lines.next()) |l| {
            const goes_on = std.mem.startsWith(u8, l, "    ");
            n = if (goes_on) n + 1 else 1;
            try expect(n <= 2);
        }
        try contains(s, " more bytes]");
    }
    // In a narrow window it takes more rows, but says something of each.
    h.app.resized(.{ .cols = 20, .rows = 20 });
    try h.app.showPermissions(.{ .places = two_approvals.places, .project_rules = rules });
    _ = try h.screen();
    try contains(h.transcript.items, "\n  allow shell: pppp\n    [1016 more byte\n    s]pppp");
    h.app.resized(.{ .cols = 200, .rows = 20 });
    try h.app.showPermissions(.{ .places = two_approvals.places, .session_approvals = approvals, .project_approvals = approvals });
    // A short one is whole, and what is cut does not look like an approval of more words.
    try expect(std.mem.indexOf(u8, h.transcript.items, "…") == null);
    // The last of 2,000 can be removed.
    for (0..260) |_| try h.typed("\x1b[6~");
    _ = try h.screen();
    try h.typed("\r");
    const f = h.action().?.forget;
    defer f.deinit();
    try expect(f.entry.scope == .project and f.entry.approval.eql(approvals[999]));
}

test "R20: two long commands that differ only at the end look different wherever one is shown" {
    const repeat = @import("../shared/shared.zig").text.repeat;
    var h = Harness.init();
    defer h.deinit();
    const a = h.arena.allocator();
    try h.app.loaded("fake/m", h.now);
    const long = "日本 " ++ repeat("word ", 100);
    const two = [_]Approval{ .{ .command = .{ .words = &.{ "run", long ++ "the first" }, .start = true } }, .{ .command = .{ .words = &.{ "run", long ++ "the other" }, .start = true } } };
    for ([_]u16{ 60, 61, 80, 120, 200 }) |cols| {
        errdefer std.debug.print("{d} columns\n", .{cols});
        h.app.resized(.{ .cols = cols, .rows = 20 });
        h.transcript.clearRetainingCapacity();
        try h.app.showPermissions(.{ .places = two_approvals.places, .project_approvals = &two });
        const list = try h.screen();
        const text_ = try std.mem.replaceOwned(u8, a, h.transcript.items, "\n    ", ""); // an entry can take two rows
        for ([_][]const u8{ text_, list }) |s| for ([_][]const u8{ " more bytes]", "the first' …\n", "the other' …\n" }) |want| try contains(s, want);
        try contains(list, "  this project · run '日本 ");
    }
    for (two, [_][]const u8{ "the first' … (this project)", "the other' … (this project)" }) |x, end| {
        const s = try entryText(a, .{ .scope = .project, .approval = x });
        try expect(std.mem.startsWith(u8, s, "run '日本 word ") and std.mem.endsWith(u8, s, end));
        try expect(width_mod.columns(s) <= 120 + " (this project)".len);
    }
    // All that is left out is counted, and the rest is there.
    for (0..40) |max| for ([_][]const u8{ "日本日本日本日本日本日本日本日本日本日本日本", "abcdefghijklmnopqrstuvwxyzabcdefghijklmnopqrstuvwxyz" }) |s| {
        const cut = try picker.shorten(a, s, max);
        const open = std.mem.indexOfScalar(u8, cut, '[') orelse return error.NotCut;
        const close = std.mem.indexOfScalar(u8, cut, ']').?;
        try expect(std.mem.startsWith(u8, s, cut[0..open]) and std.mem.endsWith(u8, s, cut[close + 1 ..]));
        const n = try std.fmt.parseInt(usize, cut[open + 1 .. std.mem.indexOfScalar(u8, cut, ' ').?], 10);
        try std.testing.expectEqual(s.len, open + n + cut.len - close - 1);
        if (max >= "[00 more bytes]".len) try expect(width_mod.columns(cut) <= max);
    };
}

test "out of memory at any point of the lists of modes and approvals frees everything once" {
    const run = struct {
        fn run(gpa: std.mem.Allocator) !void {
            var app: @import("app.zig").App = .init(gpa, .{ .cols = 60, .rows = 20 });
            defer app.deinit();
            var frames = std.heap.ArenaAllocator.init(gpa);
            defer frames.deinit();
            try app.loaded("fake/m", 0);
            for ([_][]const u8{ "/mode\r", down ++ down ++ down, "\r", down, "\r", back_tab, "/permissions\r" }) |text_| {
                var d: @import("keys.zig").Decoder = .{};
                var left = text_;
                while (d.next(&left)) |ev| try app.input(ev, 0);
                _ = try app.frame(frames.allocator(), 0);
                app.frameSeen(0);
            }
            try std.testing.expectEqual(@as(usize, 3), app.actions.items.len);
            try app.showPermissions(two_approvals);
            try app.showPermissions(two_approvals);
            try app.input(.{ .key = .{ .code = .down } }, 0);
            _ = try app.frame(frames.allocator(), 0);
            app.frameSeen(0);
            try app.input(.{ .key = .{ .code = .enter } }, 0);
            try expect(app.actions.getLast() == .forget);
        }
    }.run;
    try std.testing.checkAllAllocationFailures(std.testing.allocator, run, .{});
}

test "R4, R20: a doubled or held Enter changes no mode and removes nothing" {
    for ([_]i64{ 0, 100, 500 }) |after| {
        for ([_]Mode{ .ask, .accept_edits, .auto, .full_access }) |mode| for ([_][]const u8{ "/permissions\r", "/mode\r", "/mode full-access\r" }, 0..) |command, which_list| {
            if (which_list == 2 and mode == .full_access) continue; // is set already
            var h = Harness.init();
            defer h.deinit();
            h.app.mode = mode;
            try h.app.loaded("fake/m", h.now);
            try h.typed(command);
            if (which_list == 0) {
                try expect(h.action().? == .list_permissions);
                try h.app.showPermissions(two_approvals);
            }
            for (0..10) |_| {
                _ = try h.screen();
                h.now += after;
                try h.typed("\r");
                // The list of modes has the one that is set as the chosen one.
                while (h.action()) |a| try std.testing.expectEqual(mode, a.set_mode);
            }
            try expect(h.app.mode.? == mode and h.app.list == null);
        };
        // Held when it chose full-access from the list.
        var h = Harness.init();
        defer h.deinit();
        try h.app.loaded("fake/m", h.now);
        try h.typed("/mode\r" ++ down ++ down ++ down);
        for (0..10) |_| {
            _ = try h.screen();
            h.now += after;
            try h.typed("\r");
        }
        try expect(h.action() == null and h.app.mode.? == .ask and h.app.list == null);
    }
}

test "R4: nothing that is typed chooses full-access in the second question" {
    var h = Harness.init();
    defer h.deinit();
    try h.app.loaded("fake/m", h.now);
    for (' '..0x7f) |c| for ([_]bool{ false, true }) |twice| {
        try h.typed("/mode full-access\r");
        try h.has("Run everything without asking?  \n❯ no, go back\n  yes, ");
        for (0..@as(usize, if (twice) 2 else 1)) |_| try h.typed(&.{@intCast(c)});
        try h.has("❯ no, go back\n  yes, ");
        try h.typed("\r");
        try expect(h.action() == null and h.app.mode.? == .ask and h.app.list == null);
    };
    try std.testing.expectEqualStrings("", h.app.editor.text.items);
}

test "R4: what the lists say fits 60 columns, and says that rules still count" {
    var h = Harness.init();
    defer h.deinit();
    const said = "full-access  also what is dangerous; rules count";
    for (std.enums.values(Mode)) |mode| {
        h.app.mode = mode;
        if (h.app.phase == .loading) try h.app.loaded("fake/m", h.now);
        for (try modeItems(h.arena.allocator(), mode)) |i| try expect(2 + i.label.len + 2 + i.detail.len < 60);
        try h.typed("/mode\r");
        try h.has(said);
        try h.has(" (now)\n");
        try h.typed("\x1b");
    }
    h.app.mode = .ask;
    try h.typed("/mode full-access\r");
    try h.has("yes, " ++ said ++ "\n");
}

test "R20: whatever is typed, the first row keeps all, and only the approval itself is searched" {
    var h = Harness.init();
    defer h.deinit();
    try h.app.loaded("fake/m", h.now);
    for (' ' + 1..0x7f) |c| for ([_]bool{ false, true }) |twice| {
        try h.app.showPermissions(two_approvals);
        for (0..@as(usize, if (twice) 2 else 1)) |_| try h.typed(&.{@intCast(c)});
        try h.has("\n❯ keep all\n");
        try h.typed("\r");
        try expect(h.action() == null and h.app.list == null);
    };
    // The scope is shown, but both have it.
    for ([_][2][]const u8{
        .{ "project", "❯ keep all\nfake/m" },
        .{ "session", "❯ keep all\nfake/m" },
        .{ "of b", "❯ keep all\n  this project · web pages of b.com\nfake/m" },
        .{ "pages", "❯ keep all\n  this session · web pages of a.com\n  this project · web pages of b.com\nfake/m" },
    }) |c| {
        try h.app.showPermissions(two_approvals);
        try h.typed(c[0]);
        try h.has(c[1]);
        try h.typed("\x1b");
    }
    try h.app.showPermissions(two_approvals);
    try h.typed("b.com" ++ down);
    _ = try h.screen();
    try h.typed("\r");
    try forgotten(&h, "b.com");
}

test "R4: Shift-Tab changes no mode in a window that shows none" {
    var h = Harness.init();
    defer h.deinit();
    try h.app.loaded("fake/m", h.now);
    for ([_]@import("tty.zig").Size{ .{ .cols = 19, .rows = 20 }, .{ .cols = 60, .rows = 5 } }) |size| {
        h.app.resized(size);
        try h.typed(back_tab);
        try expect(h.action() == null and h.app.mode.? == .ask);
    }
    h.app.resized(.{ .cols = 20, .rows = 6 });
    try h.typed(back_tab);
    try modeSet(&h, .accept_edits);
    try h.has("accept-edits");
}

test "R20: Esc at a prompt that was visible stops the turn, whatever was typed just before" {
    var h = try running();
    defer h.deinit();
    try h.app.showPermissions(two_approvals);
    try h.event(may_run);
    _ = try h.screen();
    h.now += 1000;
    try h.typed("x");
    h.now += 1;
    try h.typed("\x1b");
    try expect(h.action().? == .cancel);
}

test "R20: a list ends with the session, and Ctrl-C leaves a stuck turn from a list as the screen says" {
    var h = try running();
    defer h.deinit();
    try h.app.showPermissions(two_approvals);
    try h.app.sessionClosed(0);
    try expect(h.app.list == null);
    for ([_]bool{ false, true }) |saw| {
        try h.typed("\x1b");
        try expect(h.action().? == .cancel);
        try h.typed("/mode\r");
        _ = try h.screen();
        h.now += 1500;
        if (saw) try h.has("press Ctrl-C to quit");
        try h.typed("\x03");
        if (saw) {
            try expect(h.action().? == .abandon);
            continue;
        }
        // Nothing has said so yet: it closes the list.
        try expect(h.action() == null and h.app.list == null);
        h.app.stopping = null;
    }
}

test "M3a R24: /permissions lists an approval of one MCP tool" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const items = try entryItems(arena.allocator(), &.{.{ .scope = .project, .approval = .{ .tool = "mcp__gh__list_issues" } }});
    try std.testing.expectEqualStrings("the MCP tool mcp__gh__list_issues", items[1].label);
    try std.testing.expectEqualStrings("this project · ", items[1].lead);
}
