//! What a workflow turn's final text says (M4b-1 R8): the implementer's status line
//! `{"status": S}` and the reviewer's verdict `{"approved": bool, "findings": [string]}`.
//! The last object that parses with the right shape wins. The text is model output: it is
//! read, never followed, and only its last 64 KiB.
const std = @import("std");

pub const max_read_bytes = 64 * 1024;
pub const max_findings = 50;
pub const max_finding_bytes = 2048;
/// Most `{` tried as an object's start, from the end.
pub const max_tries = 256;

pub const Said = enum { done, done_with_concerns, needs_context, blocked };
/// Null: no status line.
pub const Read = ?Said;

pub const Verdict = struct {
    approved: bool,
    findings: []const []const u8 = &.{},
    /// `no_verdict_note` when the text has none.
    note: []const u8 = "",
};

pub const no_verdict_note = "no review verdict";

pub fn readStatus(a: std.mem.Allocator, text: []const u8) error{OutOfMemory}!Read {
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    var c: Candidates = .init(text);
    while (c.next()) |obj| {
        _ = scratch.reset(.retain_capacity);
        const v = std.json.parseFromSliceLeaky(std.json.Value, scratch.allocator(), obj, .{}) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
        if (v != .object) continue;
        const s = v.object.get("status") orelse continue;
        if (s != .string) continue;
        if (said(s.string)) |x| return x;
    }
    return null;
}

fn said(s: []const u8) ?Said {
    const names = [_]struct { []const u8, Said }{ .{ "DONE", .done }, .{ "DONE_WITH_CONCERNS", .done_with_concerns }, .{ "NEEDS_CONTEXT", .needs_context }, .{ "BLOCKED", .blocked } };
    for (names) |n| if (std.mem.eql(u8, s, n[0])) return n[1];
    return null;
}

/// The findings are in `a`.
pub fn readVerdict(a: std.mem.Allocator, text: []const u8) error{OutOfMemory}!Verdict {
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    var c: Candidates = .init(text);
    next: while (c.next()) |obj| {
        _ = scratch.reset(.retain_capacity);
        const v = std.json.parseFromSliceLeaky(std.json.Value, scratch.allocator(), obj, .{}) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue,
        };
        if (v != .object) continue;
        const approved = v.object.get("approved") orelse continue;
        if (approved != .bool) continue;
        const items: []const std.json.Value = if (v.object.get("findings")) |f| switch (f) {
            .array => |arr| arr.items,
            else => continue,
        } else &.{};
        for (items) |x| if (x != .string) continue :next;
        var findings: std.ArrayList([]const u8) = .empty;
        for (items[0..@min(items.len, max_findings)]) |x| try findings.append(a, try a.dupe(u8, cut(x.string, max_finding_bytes)));
        return .{ .approved = approved.bool, .findings = findings.items };
    }
    return .{ .approved = false, .note = no_verdict_note };
}

/// `s` cut to at most `max` bytes at a character boundary.
fn cut(s: []const u8, max: usize) []const u8 {
    var n = @min(s.len, max);
    while (n > 0 and n < s.len and s[n] & 0xC0 == 0x80) n -= 1;
    return s[0..n];
}

/// The objects of the text's last 64 KiB, the one that starts last first: each `{` from the
/// end, at most `max_tries`, with the end its braces give.
const Candidates = struct {
    text: []const u8,
    before: usize,
    tries: usize = 0,

    fn init(text: []const u8) Candidates {
        var at = text.len -| max_read_bytes;
        while (at < text.len and text[at] & 0xC0 == 0x80) at += 1;
        const t = text[at..];
        return .{ .text = t, .before = t.len };
    }

    fn next(c: *Candidates) ?[]const u8 {
        while (c.tries < max_tries) {
            const at = std.mem.lastIndexOfScalar(u8, c.text[0..c.before], '{') orelse return null;
            c.before = at;
            c.tries += 1;
            if (objectEnd(c.text, at)) |end| return c.text[at..end];
        }
        return null;
    }
};

/// The end (exclusive) of the object whose `{` is at `start`, counting braces outside JSON
/// strings; null when it does not close.
fn objectEnd(text: []const u8, start: usize) ?usize {
    var depth: usize = 0;
    var in_string = false;
    var i = start;
    while (i < text.len) : (i += 1) {
        const ch = text[i];
        if (in_string) {
            if (ch == '\\') {
                i += 1;
            } else if (ch == '"') in_string = false;
            continue;
        }
        switch (ch) {
            '"' => in_string = true,
            '{' => depth += 1,
            '}' => {
                depth -= 1;
                if (depth == 0) return i + 1;
            },
            else => {},
        }
    }
    return null;
}

const testing = std.testing;
const repeat = @import("fuzz_seed").repeat;

fn st(text: []const u8) !Read {
    return readStatus(testing.allocator, text);
}

test "M4b-1 R8: the last status object wins; nested braces and braces in strings" {
    try testing.expectEqual(@as(Read, .done), try st("All good.\n{\"status\": \"DONE\"}"));
    try testing.expectEqual(@as(Read, .blocked), try st("{\"status\":\"DONE\"} then later {\"status\": \"BLOCKED\"}\n"));
    try testing.expectEqual(@as(Read, .done_with_concerns), try st("{\"status\":\"DONE_WITH_CONCERNS\",\"why\":{\"a\":\"} {\\\"status\\\":\\\"BLOCKED\\\"}\"}}"));
    try testing.expectEqual(@as(Read, .needs_context), try st("text { not json } {\"status\":\"NEEDS_CONTEXT\"} {\"other\":1}"));
    try testing.expectEqual(@as(Read, .done), try st("```json\n{\"status\": \"DONE\", \"notes\": [\"{\", \"}\"]}\n```"));
}

test "M4b-1 R8: no object, or an invalid value, is no status" {
    try testing.expectEqual(@as(Read, null), try st(""));
    try testing.expectEqual(@as(Read, null), try st("done, I think"));
    try testing.expectEqual(@as(Read, null), try st("{\"status\":\"done\"}"));
    try testing.expectEqual(@as(Read, null), try st("{\"status\":1}"));
    try testing.expectEqual(@as(Read, null), try st("{\"status\":\"DONE\""));
    // An invalid one after a valid one: the valid one counts.
    try testing.expectEqual(@as(Read, .done), try st("{\"status\":\"DONE\"} {\"status\":\"MAYBE\"}"));
}

test "M4b-1 R8: only the last 64 KiB is read" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const filler = try a.alloc(u8, max_read_bytes);
    @memset(filler, 'x');
    const early = try std.mem.concat(a, u8, &.{ "{\"status\":\"BLOCKED\"}", filler });
    try testing.expectEqual(@as(Read, null), try st(early));
    try testing.expectEqual(@as(Read, .done), try st(try std.mem.concat(a, u8, &.{ early, "{\"status\":\"DONE\"}" })));
}

test "M4b-1 R8: the verdict, no verdict, and the findings' caps" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const yes = try readVerdict(a, "Looks right.\n{\"approved\": true, \"findings\": []}");
    try testing.expect(yes.approved);
    try testing.expectEqual(@as(usize, 0), yes.findings.len);
    const no = try readVerdict(a, "{\"approved\": false, \"findings\": [\"a.zig: the loop never ends\", \"no test\"]}");
    try testing.expect(!no.approved);
    try testing.expectEqualStrings("no test", no.findings[1]);
    const bare = try readVerdict(a, "{\"approved\": false}");
    try testing.expect(!bare.approved and bare.findings.len == 0 and bare.note.len == 0);
    const none = try readVerdict(a, "I approve. {\"approved\": \"yes\"} {\"findings\": [1]}");
    try testing.expect(!none.approved);
    try testing.expectEqualStrings(no_verdict_note, none.note);
    const bad = try readVerdict(a, "{\"approved\": true, \"findings\": [1]}");
    try testing.expectEqualStrings(no_verdict_note, bad.note);
    // 60 findings: 50 kept. (The whole verdict must fit in the 64 KiB that is read.)
    var text: std.ArrayList(u8) = .empty;
    try text.appendSlice(a, "{\"approved\": false, \"findings\": [");
    for (0..60) |i| try text.print(a, "{s}\"finding {d}\"", .{ if (i > 0) "," else "", i });
    try text.appendSlice(a, "]}");
    const capped = try readVerdict(a, text.items);
    try testing.expectEqual(@as(usize, max_findings), capped.findings.len);
    try testing.expectEqualStrings("finding 49", capped.findings[49]);
    // A finding of 3000 bytes is cut to 2 KiB at a character boundary.
    const long = try readVerdict(a, "{\"approved\": false, \"findings\": [\"" ++ repeat("é", 1500) ++ "\"]}");
    try testing.expectEqual(@as(usize, max_finding_bytes), long.findings[0].len);
    try testing.expect(std.unicode.utf8ValidateSlice(long.findings[0]));
}
