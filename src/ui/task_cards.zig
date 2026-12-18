//! M3b R24: a task's card. While a task runs, the finished calls of its child are kept here
//! (`Store`), the last one under the task's row; its card lists them and ends with the status,
//! the count of calls and the time.
const std = @import("std");
const shared = @import("../shared/shared.zig");
const cards = @import("cards.zig");
const picker = @import("picker.zig");
const style = @import("style.zig");
const wrap_mod = @import("wrap.zig");
const chat = shared.chat;
const Row = wrap_mod.Row;
const Span = style.Span;

/// R35.
pub const max_lines = 20;
pub const max_line_bytes = 200;
/// The tasks of one turn (`subagent.max_tasks_per_turn`).
pub const max_tasks = 32;

const faint: style.Style = .{ .fg = .gray };

const Task = struct {
    id: []u8,
    /// A ring of the last `max_lines` lines; owned.
    lines: [max_lines][]u8 = undefined,
    start: usize = 0,
    len: usize = 0,
    /// Every line ever added.
    count: u32 = 0,

    fn at(t: *const Task, i: usize) []const u8 {
        return t.lines[(t.start + i) % max_lines];
    }
};

/// The lines of the tasks that run. App's: used on the main task only.
pub const Store = struct {
    tasks: std.ArrayList(Task) = .empty,

    pub fn add(s: *Store, gpa: std.mem.Allocator, id: []const u8, line: []const u8) !void {
        const t = s.find(id) orelse t: {
            // More tasks than a turn may start: their lines are not kept.
            if (s.tasks.items.len == max_tasks) return;
            const own_id = try gpa.dupe(u8, id);
            errdefer gpa.free(own_id);
            try s.tasks.append(gpa, .{ .id = own_id });
            break :t &s.tasks.items[s.tasks.items.len - 1];
        };
        const own = try gpa.dupe(u8, line[0..cut(line, max_line_bytes)]);
        if (t.len == max_lines) {
            gpa.free(t.lines[t.start]);
            t.lines[t.start] = own;
            t.start = (t.start + 1) % max_lines;
        } else {
            t.lines[(t.start + t.len) % max_lines] = own;
            t.len += 1;
        }
        t.count +|= 1;
    }

    pub fn last(s: *const Store, id: []const u8) ?[]const u8 {
        const t = s.findConst(id) orelse return null;
        return if (t.len == 0) null else t.at(t.len - 1);
    }

    pub fn drop(s: *Store, gpa: std.mem.Allocator, id: []const u8) void {
        for (s.tasks.items, 0..) |*t, i| if (std.mem.eql(u8, t.id, id)) {
            free(gpa, t);
            _ = s.tasks.orderedRemove(i);
            return;
        };
    }

    /// Frees everything; the store is empty and usable afterwards.
    pub fn deinit(s: *Store, gpa: std.mem.Allocator) void {
        for (s.tasks.items) |*t| free(gpa, t);
        s.tasks.deinit(gpa);
        s.tasks = .empty;
    }

    fn find(s: *Store, id: []const u8) ?*Task {
        for (s.tasks.items) |*t| if (std.mem.eql(u8, t.id, id)) return t;
        return null;
    }

    fn findConst(s: *const Store, id: []const u8) ?*const Task {
        for (s.tasks.items) |*t| if (std.mem.eql(u8, t.id, id)) return t;
        return null;
    }

    fn free(gpa: std.mem.Allocator, t: *Task) void {
        for (0..t.len) |i| gpa.free(t.lines[(t.start + i) % max_lines]);
        gpa.free(t.id);
    }
};

/// The bytes of `text` up to `most`, ending on a whole character.
fn cut(text: []const u8, most: usize) usize {
    var n = @min(text.len, most);
    while (n > 0 and n < text.len and text[n] & 0xC0 == 0x80) n -= 1;
    return n;
}

/// R24: `<mark> <name>  <arg>`, one line, at most `max_line_bytes`.
pub fn childLine(arena: std.mem.Allocator, name: []const u8, arg: []const u8, status: chat.ToolStatus) ![]const u8 {
    const mark = switch (status) {
        .ok => "✓",
        .failed, .denied => "✗",
        .cancelled, .interrupted => "–",
    };
    const line = try std.fmt.allocPrint(arena, "{s} {s}  {s}", .{ mark, try picker.oneLine(arena, name), try picker.oneLine(arena, arg) });
    return line[0..cut(line, max_line_bytes)];
}

/// R24: a task call's title, `<description> · <agent>`; "" when its arguments are not JSON.
pub fn mainArg(arena: std.mem.Allocator, args_json: []const u8) ![]const u8 {
    const Args = struct { description: []const u8 = "", agent: []const u8 = "" };
    const args = std.json.parseFromSliceLeaky(Args, arena, args_json, .{ .ignore_unknown_fields = true }) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return "",
    };
    const d = try picker.oneLine(arena, args.description);
    const n = try picker.oneLine(arena, args.agent);
    const text = try std.fmt.allocPrint(arena, "{s} · {s}", .{ d[0..cut(d, 100)], n[0..cut(n, 64)] });
    return text;
}

fn faintRow(arena: std.mem.Allocator, text: []const u8, width: usize) !Row {
    return picker.cut(arena, &.{.{ .text = text, .style = faint }}, width);
}

/// R24: under a running task's row.
pub fn liveRow(arena: std.mem.Allocator, line: []const u8, width: usize) !Row {
    return faintRow(arena, try std.fmt.allocPrint(arena, "    {s}", .{line}), width);
}

/// The value of `name: ` in the head of a task's result (before its first blank line).
fn field(content: []const u8, name: []const u8) ?[]const u8 {
    var it = std.mem.splitScalar(u8, content, '\n');
    while (it.next()) |l| {
        if (l.len == 0) return null;
        if (std.mem.startsWith(u8, l, name) and std.mem.startsWith(u8, l[name.len..], ": ")) return l[name.len + 2 ..];
    }
    return null;
}

/// R24: the card of the task call `id`. A call that never started gets the ordinary card.
pub fn card(arena: std.mem.Allocator, store: *const Store, id: []const u8, f: cards.Finished, width: usize) ![]const Row {
    if (!std.mem.startsWith(u8, f.content, "task_id: ")) return cards.card(arena, f, width);
    var head = f;
    head.content = "";
    var rows: std.ArrayList(Row) = .empty;
    try rows.appendSlice(arena, try cards.card(arena, head, width));
    var count: u32 = 0;
    if (store.findConst(id)) |t| {
        count = t.count;
        const earlier = t.count - @as(u32, @intCast(t.len));
        if (earlier > 0) try rows.append(arena, try faintRow(arena, try std.fmt.allocPrint(arena, "  … {d} earlier", .{earlier}), width));
        for (0..t.len) |i| try rows.append(arena, try faintRow(arena, try std.fmt.allocPrint(arena, "  {s}", .{t.at(i)}), width));
    }
    const status = field(f.content, "status") orelse "done";
    const what = if (std.mem.eql(u8, status, "failed"))
        try std.fmt.allocPrint(arena, "failed: {s}", .{try picker.oneLine(arena, field(f.content, "error") orelse "")})
    else
        try picker.oneLine(arena, status);
    try rows.append(arena, try faintRow(arena, try std.fmt.allocPrint(arena, "  {s} · {d} tool call{s} · {s}", .{ what, count, if (count == 1) "" else "s", try cards.duration(arena, f.elapsed_ms) }), width));
    return rows.items;
}

// ---------------------------------------------------------------- tests

const T = std.testing;

fn shown(arena: std.mem.Allocator, rows: []const Row) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (rows) |r| {
        for (r.spans) |s| try out.appendSlice(arena, s.text);
        try out.append(arena, '\n');
    }
    return out.items;
}

test "M3b R24, R35: a card keeps a task's last 20 calls and counts the ones before" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var store: Store = .{};
    defer store.deinit(T.allocator);
    for (0..25) |i| try store.add(T.allocator, "t1", try std.fmt.allocPrint(a, "✓ read  f{d}", .{i}));
    try store.add(T.allocator, "t2", "✗ shell  ls");
    try T.expectEqualStrings("✓ read  f24", store.last("t1").?);
    const f: cards.Finished = .{ .name = "task", .arg = "Find auth · explore", .status = .ok, .elapsed_ms = 2000, .content = "task_id: 0123456789abcdef0123\nagent: explore\nstatus: done\n\nFound it." };
    const text = try shown(a, try card(a, &store, "t1", f, 80));
    var want: std.ArrayList(u8) = .empty;
    try want.appendSlice(a, "✓ task  Find auth · explore  (2.0 s)\n  … 5 earlier\n");
    for (5..25) |i| try want.print(a, "  ✓ read  f{d}\n", .{i});
    try want.appendSlice(a, "  done · 25 tool calls · 2.0 s\n");
    try T.expectEqualStrings(want.items, text);
    store.drop(T.allocator, "t1");
    try T.expectEqual(null, store.last("t1"));
    try T.expectEqualStrings("✗ shell  ls", store.last("t2").?);
}

test "M3b R24: the end line of a failed, a cancelled and a capped task; a refusal's card" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var store: Store = .{};
    defer store.deinit(T.allocator);
    try store.add(T.allocator, "t1", "✓ glob  *");
    const head = "task_id: 0123456789abcdef0123\nagent: general\n";
    try T.expectEqualStrings("✗ task  Fix · general  (failed, 1.0 s)\n  ✓ glob  *\n  failed: HTTP 500 · 1 tool call · 1.0 s\n", try shown(a, try card(a, &store, "t1", .{ .name = "task", .arg = "Fix · general", .status = .failed, .elapsed_ms = 1000, .content = head ++ "status: failed\nerror: HTTP 500\n\nthe agent ended without a final message" }, 80)));
    try T.expectEqualStrings("– task  Fix · general  (cancelled, 1.0 s)\n  cancelled · 0 tool calls · 1.0 s\n", try shown(a, try card(a, &store, "none", .{ .name = "task", .arg = "Fix · general", .status = .cancelled, .elapsed_ms = 1000, .content = head ++ "status: cancelled\n\nx" }, 80)));
    try T.expectEqualStrings("✓ task  Fix · general  (1.0 s)\n  ✓ glob  *\n  step limit · 1 tool call · 1.0 s\n", try shown(a, try card(a, &store, "t1", .{ .name = "task", .arg = "Fix · general", .status = .ok, .elapsed_ms = 1000, .content = head ++ "status: step limit\n\nx" }, 80)));
    const refused = try shown(a, try card(a, &store, "t9", .{ .name = "task", .arg = "", .status = .failed, .elapsed_ms = 0, .content = "worktree: true needs a git repository" }, 80));
    try T.expect(std.mem.indexOf(u8, refused, "worktree: true needs a git repository") != null);
}

test "M3b R24: a task's title and its child lines" {
    var arena = std.heap.ArenaAllocator.init(T.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try T.expectEqualStrings("Find auth · explore", try mainArg(a, "{\"description\":\"Find auth\",\"prompt\":\"p\",\"agent\":\"explore\"}"));
    // `picker.oneLine` (`sanitize.line`) takes control characters out (BEL: `ESC B` is a whole
    // escape sequence, which goes with its `B`).
    try T.expectEqualStrings("AB · x", try mainArg(a, "{\"description\":\"A\\u0007B\",\"agent\":\"x\"}"));
    try T.expectEqualStrings("", try mainArg(a, "nope"));
    try T.expectEqualStrings("✓ read  src/a.zig", try childLine(a, "read", "src/a.zig", .ok));
    try T.expectEqualStrings("✗ shell  ls", try childLine(a, "shell", "ls", .failed));
    try T.expectEqualStrings("✗ shell  ls", try childLine(a, "shell", "ls", .denied));
    try T.expectEqualStrings("– shell  ls", try childLine(a, "shell", "ls", .cancelled));
    const long = try childLine(a, "read", shared.text.repeat("é", 200), .ok);
    try T.expect(long.len <= max_line_bytes and std.unicode.utf8ValidateSlice(long));
    try T.expectEqualStrings("    ✓ read  x\n", try shown(a, &.{try liveRow(a, "✓ read  x", 80)}));
}

test "M3b R35: at most 32 tasks are kept" {
    var store: Store = .{};
    defer store.deinit(T.allocator);
    var buf: [8]u8 = undefined;
    for (0..40) |i| try store.add(T.allocator, try std.fmt.bufPrint(&buf, "t{d}", .{i}), "✓ read  x");
    try T.expectEqual(@as(usize, max_tasks), store.tasks.items.len);
    try T.expectEqual(null, store.last("t39"));
}
