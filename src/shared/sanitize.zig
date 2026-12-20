//! Makes text from models, tools, files and the user safe to write to a terminal.
//!
//! `Stream` takes text in pieces of any size and gives the same output for any split. Escape
//! sequences go as a whole, so does every other control character but line break and tab, and
//! so do the characters that reorder text (U+202A–U+202E, U+2066–U+2069). Invalid UTF-8
//! becomes U+FFFD. A sequence that does not end hides at most `max_sequence_bytes`, and never
//! anything after the next line break.
//!
//! `visible` shows controls instead of removing them, for text that the user approves.
const std = @import("std");

pub const max_sequence_bytes = 4096;

pub const Stream = struct {
    state: State = .ground,
    /// Bytes hidden by the sequence being skipped.
    hidden: usize = 0,
    /// The start of a character that the next piece completes.
    part: [4]u8 = undefined,
    part_len: u3 = 0,

    /// `string`: OSC, DCS, APC, PM or SOS, up to BEL or ST.
    const State = enum { ground, escape, escape_more, csi, string, string_escape };

    /// Appends the safe form of `bytes` to `out`.
    pub fn feed(self: *Stream, gpa: std.mem.Allocator, out: *std.ArrayList(u8), bytes: []const u8) !void {
        var i: usize = 0;
        while (i < bytes.len) {
            if (self.part_len == 0 and self.state == .ground) {
                // Plain ASCII in one go.
                const start = i;
                while (i < bytes.len and bytes[i] >= 0x20 and bytes[i] < 0x7f) i += 1;
                try out.appendSlice(gpa, bytes[start..i]);
                if (i == bytes.len) return;
            }
            const b = bytes[i];
            if (self.part_len > 0) {
                const need = std.unicode.utf8ByteSequenceLength(self.part[0]) catch unreachable;
                if (b & 0xc0 != 0x80) {
                    // Cut short: one U+FFFD, and `b` is looked at again.
                    const len = self.part_len;
                    self.part_len = 0;
                    try self.take(gpa, out, 0xfffd, len);
                    continue;
                }
                self.part[self.part_len] = b;
                self.part_len += 1;
                i += 1;
                if (self.part_len < need) continue;
                self.part_len = 0;
                try self.take(gpa, out, std.unicode.utf8Decode(self.part[0..need]) catch 0xfffd, need);
                continue;
            }
            i += 1;
            const len = std.unicode.utf8ByteSequenceLength(b) catch {
                try self.take(gpa, out, 0xfffd, 1);
                continue;
            };
            if (len == 1) {
                try self.take(gpa, out, b, 1);
            } else {
                self.part[0] = b;
                self.part_len = 1;
            }
        }
    }

    /// The end of the text: a character that was cut off becomes U+FFFD.
    pub fn finish(self: *Stream, gpa: std.mem.Allocator, out: *std.ArrayList(u8)) !void {
        if (self.part_len > 0) {
            try self.take(gpa, out, 0xfffd, self.part_len);
        }
        self.* = .{};
    }

    fn take(self: *Stream, gpa: std.mem.Allocator, out: *std.ArrayList(u8), cp: u21, len: usize) !void {
        if (self.state != .ground) {
            self.hidden += len;
            if (cp == '\n' or self.hidden > max_sequence_bytes) self.state = .ground;
        }
        switch (self.state) {
            .ground => {},
            .escape, .escape_more => {
                if (cp == 0x1b) return self.enter(.escape);
                if (self.state == .escape) switch (cp) {
                    '[' => return self.go(.csi),
                    ']', 'P', 'X', '^', '_' => return self.go(.string),
                    else => {},
                };
                if (cp >= 0x20 and cp <= 0x2f) return self.go(.escape_more);
                self.state = .ground;
                if (cp > 0x2f and cp < 0x7f) return;
                // Not part of a sequence: judged like any other character.
            },
            .csi => {
                if (cp == 0x1b) return self.enter(.escape);
                if (cp >= 0x20 and cp <= 0x3f) return;
                self.state = .ground;
                if (cp >= 0x40 and cp < 0x7f) return;
            },
            .string => switch (cp) {
                0x07, 0x18, 0x1a, 0x9c => return self.go(.ground),
                0x1b => return self.go(.string_escape),
                else => return,
            },
            .string_escape => {
                if (cp == '\\') return self.go(.ground);
                // Any other sequence ends the string and starts here.
                self.state = .escape;
                return self.take(gpa, out, cp, 0);
            },
        }
        switch (cp) {
            0x1b => return self.enter(.escape),
            0x9b => return self.enter(.csi),
            0x90, 0x98, 0x9d, 0x9e, 0x9f => return self.enter(.string),
            else => {},
        }
        if (isRemoved(cp)) return;
        var buf: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(cp, &buf) catch unreachable;
        try out.appendSlice(gpa, buf[0..n]);
    }

    fn enter(self: *Stream, state: State) void {
        self.state = state;
        self.hidden = 1;
    }
    fn go(self: *Stream, state: State) void {
        self.state = state;
    }
};

fn isControl(cp: u21) bool {
    return cp < 0x20 or (cp >= 0x7f and cp < 0xa0);
}
fn isReordering(cp: u21) bool {
    return (cp >= 0x202a and cp <= 0x202e) or (cp >= 0x2066 and cp <= 0x2069);
}
fn isRemoved(cp: u21) bool {
    return (isControl(cp) and cp != '\n' and cp != '\t') or isReordering(cp);
}

/// The safe form of a whole text. Caller owns it.
pub fn strip(gpa: std.mem.Allocator, bytes: []const u8) ![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var s: Stream = .{};
    try s.feed(gpa, &out, bytes);
    try s.finish(gpa, &out);
    return out.toOwnedSlice(gpa);
}

/// `strip` for one line: line breaks and tabs become spaces. Caller owns it.
pub fn line(gpa: std.mem.Allocator, bytes: []const u8) ![]u8 {
    const out = try strip(gpa, bytes);
    std.mem.replaceScalar(u8, out, '\n', ' ');
    std.mem.replaceScalar(u8, out, '\t', ' ');
    return out;
}

/// `bytes` as one line on `w`, as it is: every control character (line breaks and tabs too),
/// every character that reorders text, and every byte that is not part of valid UTF-8 becomes
/// `replacement`, one for each. Never longer than `bytes`.
pub fn writeLine(w: *std.Io.Writer, bytes: []const u8, replacement: u8) std.Io.Writer.Error!void {
    var start: usize = 0;
    var i: usize = 0;
    while (i < bytes.len) {
        const b = bytes[i];
        if (b >= 0x20 and b < 0x7f) {
            i += 1;
            continue;
        }
        const n = std.unicode.utf8ByteSequenceLength(b) catch 0;
        const cp: ?u21 = if (n == 0 or i + n > bytes.len) null else std.unicode.utf8Decode(bytes[i..][0..n]) catch null;
        if (cp) |c| {
            if (!isControl(c) and !isReordering(c)) {
                i += n;
                continue;
            }
        }
        try w.writeAll(bytes[start..i]);
        try w.writeByte(replacement);
        i += if (cp != null) n else 1;
        start = i;
    }
    try w.writeAll(bytes[start..]);
}

/// `bytes` with control and reordering characters written out (`\x1b`, `\u{202e}`), and bytes
/// that are not UTF-8 as `\xff`. Line breaks and tabs stay: cx lays them out itself, and code
/// is full of them. Nothing is left out. Caller owns it.
pub fn visible(gpa: std.mem.Allocator, bytes: []const u8) ![]u8 {
    // Measured first: the text can be large, and grow a lot.
    const out = try gpa.alloc(u8, visibleLen(bytes));
    var n: usize = 0;
    var i: usize = 0;
    while (i < bytes.len) {
        var buf: [10]u8 = undefined;
        const p = piece(bytes, i, &buf);
        @memcpy(out[n..][0..p.shown.len], p.shown);
        n += p.shown.len;
        i += p.len;
    }
    return out;
}

/// The length of `visible(bytes)`. When it is `bytes.len`, nothing is written out.
pub fn visibleLen(bytes: []const u8) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (i < bytes.len) {
        var buf: [10]u8 = undefined;
        const p = piece(bytes, i, &buf);
        n += p.shown.len;
        i += p.len;
    }
    return n;
}

/// The character at `i`, or a byte that does not start one, as `visible` shows it.
fn piece(bytes: []const u8, i: usize, buf: *[10]u8) struct { len: usize, shown: []const u8 } {
    const b = bytes[i];
    if (b >= 0x20 and b < 0x7f) return .{ .len = 1, .shown = bytes[i..][0..1] };
    const n = std.unicode.utf8ByteSequenceLength(b) catch 0;
    const cp: ?u21 = if (n == 0 or i + n > bytes.len) null else std.unicode.utf8Decode(bytes[i..][0..n]) catch null;
    if (cp) |c| if (!isRemoved(c)) return .{ .len = n, .shown = bytes[i..][0..n] };
    const hex = "0123456789abcdef";
    if (cp == null or cp.? < 0x80) {
        buf[0..4].* = .{ '\\', 'x', hex[b >> 4], hex[b & 15] };
        return .{ .len = 1, .shown = buf[0..4] };
    }
    return .{ .len = n, .shown = std.fmt.bufPrint(buf, "\\u{{{x}}}", .{cp.?}) catch unreachable };
}

// ---------------------------------------------------------------- tests

const repeat = @import("fuzz_seed").repeat;

fn expectStripped(want: []const u8, in: []const u8) !void {
    const gpa = std.testing.allocator;
    const whole = try strip(gpa, in);
    defer gpa.free(whole);
    try std.testing.expectEqualStrings(want, whole);
    for (0..in.len + 1) |cut| {
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(gpa);
        var s: Stream = .{};
        try s.feed(gpa, &out, in[0..cut]);
        try s.feed(gpa, &out, in[cut..]);
        try s.finish(gpa, &out);
        try std.testing.expectEqualStrings(want, out.items);
    }
}

test "R8: sequences and controls go, text stays, for every split" {
    const cases = [_][2][]const u8{
        .{ "plain\ttext\n", "plain\ttext\n" },
        .{ "a red b", "a \x1b[1;31mred\x1b[0m b" },
        .{ "ab", "a\x1b]52;c;AAAA\x07b" },
        .{ "ab", "a\x1b]8;;http://x\x1b\\b" },
        .{ "ab", "a\x1bP+q544e\x1b\\b" },
        .{ "ab", "a\x1b[2J\x1b(Bb" },
        .{ "ab", "a\u{9b}31mb" },
        .{ "ab", "a\u{9d}0;title\u{9c}b" },
        .{ "a\nb", "a\r\nb" },
        .{ "ab", "a\x00\x08\x7f\u{85}b" },
        .{ "ab", "a\u{202e}\u{2066}b" },
        .{ "a\u{fffd}b", "a\xffb" },
        .{ "a\u{fffd}b", "a\xe6\x97b" },
        .{ "日本", "日本" },
        .{ "a\u{fffd}", "a\xe6\x97" },
        // Not finished: hidden to the end of the line only.
        .{ "a\nb", "a\x1b]0;never ends\nb" },
        .{ "a\nb", "a\x1b[31\nb" },
        .{ "a", "a\x1b" },
        .{ "日", "\x1b[3日" },
        // A string cut off by another sequence.
        .{ "x", "\x1b]0;t\x1b[31mx" },
    };
    for (cases) |c| try expectStripped(c[0], c[1]);
}

test "R8: an unfinished sequence hides at most 4,096 bytes" {
    const gpa = std.testing.allocator;
    const in = "\x1b]" ++ @as([max_sequence_bytes]u8, @splat('x')) ++ "seen";
    const out = try strip(gpa, in);
    defer gpa.free(out);
    try std.testing.expect(std.mem.endsWith(u8, out, "seen"));
    try std.testing.expect(in.len - out.len <= max_sequence_bytes + 1);
}

test "R8: characters cut short count in full towards the limit" {
    const gpa = std.testing.allocator;
    const out = try strip(gpa, "\x1b]" ++ repeat("\xf0\x9f\x98", 4000) ++ "seen");
    defer gpa.free(out);
    try std.testing.expect(std.mem.endsWith(u8, out, "seen"));
    // Every cut character after the limit shows as one U+FFFD; at most 4,096 bytes are hidden.
    const shown = std.mem.count(u8, out, "\u{fffd}");
    try std.testing.expect(2 + (4000 - shown) * 3 <= max_sequence_bytes);
}

test "R14: visible writes controls out and keeps everything else" {
    const gpa = std.testing.allocator;
    const out = try visible(gpa, "rm \x1b[8m-rf\x7f\t\u{202e}日\xff\u{9b}\nend");
    defer gpa.free(out);
    try std.testing.expectEqualStrings("rm \\x1b[8m-rf\\x7f\t\\u{202e}日\\xff\\u{9b}\nend", out);
}

test "fuzz: sanitize_terminal" {
    const Probe = struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            // Enough to pass the limit; more only makes every run slower.
            var buf: [max_sequence_bytes + 1024]u8 = undefined;
            const in = buf[0..smith.slice(&buf)];
            const gpa = std.testing.allocator;
            const whole = try strip(gpa, in);
            defer gpa.free(whole);
            var it = (try std.unicode.Utf8View.init(whole)).iterator();
            while (it.nextCodepoint()) |cp| if (isRemoved(cp)) return error.ControlCharacterLeft;
            var out: std.ArrayList(u8) = .empty;
            defer out.deinit(gpa);
            var s: Stream = .{};
            // Bytes since the last one that can start a sequence, while one is being skipped.
            var hidden: usize = 0;
            for (in) |*b| {
                try s.feed(gpa, &out, b[0..1]);
                hidden = if (s.state == .ground or b.* == 0x1b or b.* == 0xc2) 0 else hidden + 1;
                // A character is counted when its last byte is there.
                if (hidden > max_sequence_bytes + 3) return error.TooMuchHidden;
            }
            try s.finish(gpa, &out);
            try std.testing.expectEqualStrings(whole, out.items);
            const shown = try visible(gpa, in);
            defer gpa.free(shown);
            it = (try std.unicode.Utf8View.init(shown)).iterator();
            while (it.nextCodepoint()) |cp| if (isRemoved(cp)) return error.ControlCharacterLeft;
            var one_buf: [buf.len]u8 = undefined;
            var one: std.Io.Writer = .fixed(&one_buf);
            try writeLine(&one, in, '?');
            it = (try std.unicode.Utf8View.init(one.buffered())).iterator();
            while (it.nextCodepoint()) |cp| if (isControl(cp) or isReordering(cp)) return error.ControlCharacterLeft;
        }
    };
    try std.testing.fuzz({}, Probe.run, .{ .corpus = &(@import("fuzz_seed").slices(.{
        "a\x1b[1;31mred\x1b[0m",                           "\x1b]52;c;AAAA\x07x",         "\x1bP1\x1b\\\u{9b}2J", "\xe6\x97\n\x1b]never",
        "\x1b]" ++ repeat("\xf0\x9f\x98", 1600) ++ "seen", "\x1b[" ++ repeat("1;", 2200),
        "\x1b]" ++ repeat("日", 1500),
        "\u{9b}\u{202e}\u{85}",
    }) ++ @import("fuzz_corpus").sanitize_terminal.*) });
}

test "a line has no line breaks, tabs, controls or reordering" {
    const got = try line(std.testing.allocator, "a\nb\tc\r\u{9b}2Jd\u{202e}e\x1b[1mf\x7fé");
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings("a b cdefé", got);
}

test "writeLine: C0, C1 and reordering characters and bytes that are not UTF-8 become the replacement" {
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try writeLine(&w, "a\nb\tc\x1b[1m\xc2\x9b31m\u{85}d\u{202e}e\u{2066}f\xff\xc3g\x7fé日", '?');
    try std.testing.expectEqualStrings("a?b?c?[1m?31m?d?e?f??g?é日", w.buffered());
    // A character cut off at the end.
    w = .fixed(&buf);
    try writeLine(&w, "ok\xe6\x97", ' ');
    try std.testing.expectEqualStrings("ok  ", w.buffered());
}
