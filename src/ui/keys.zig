//! Turns terminal input into keys and pastes. A sequence may arrive in any number of pieces;
//! the result does not depend on where it was cut. Bytes that mean nothing to cx are dropped.
//!
//! An `ESC` byte alone can be the Esc key or the start of a sequence: after `esc_wait_ms`
//! without another byte, the caller calls `flush`. Every longer sequence waits for its end,
//! because a paste marker that was cut must never turn into typed keys.
//!
//! The exception is a string, such as a terminal's reply `ESC ] 11 ; colour BEL`: it starts
//! like a typed Alt-], Alt-P, Alt-_, Alt-^ or Alt-X. Until it looks like a reply that terminals
//! send, its bytes are held, and a pause, a control character or too many bytes turn them into
//! the keys they would be. Only text that arrives without a pause and then ends like a string
//! (BEL or `ESC \`) is taken for one by mistake.
//!
//! Known limit: a paste that itself contains `ESC [ 2 0 1 ~` ends there, and the rest of it
//! counts as typed. Nothing in the input tells the two apart; cx relies on the terminal to take
//! the marker out of what it pastes.
const std = @import("std");

pub const esc_wait_ms = 25;
/// Longer sequences are dropped whole.
pub const max_sequence_bytes = 32;

/// A string that may still be typed text is held up to this length, and is text beyond it.
pub const max_held_bytes = 256;
/// A reply is dropped up to this length; what follows counts as typed.
pub const max_string_bytes = 1024;

pub const Code = union(enum) { char: u21, enter, tab, backspace, delete, esc, up, down, left, right, home, end, page_up, page_down };
pub const Key = struct {
    code: Code,
    ctrl: bool = false,
    alt: bool = false,
    shift: bool = false,

    /// `c` with Ctrl and nothing else.
    pub fn isCtrl(k: Key, c: u21) bool {
        return k.ctrl and !k.alt and k.code == .char and k.code.char == c;
    }
    pub fn plain(k: Key) bool {
        return !k.ctrl and !k.alt and !k.shift;
    }

    /// What a line break in pasted text can come as.
    pub fn breaksLine(k: Key) bool {
        return (k.code == .enter and k.plain()) or k.isCtrl('j');
    }
};

pub const Event = union(enum) {
    key: Key,
    paste_start,
    /// Raw bytes, valid until the next call. A paste can come in many of them.
    paste: []const u8,
    paste_end,
};

const paste_end_marker = "\x1b[201~";

/// What comes behind a key, see `Decoder.textFollows`.
/// `nothing`: none yet, so it is not known.
pub const Follows = enum { text, other, nothing };

pub const Decoder = struct {
    state: State = .ground,
    buf: [max_sequence_bytes]u8 = undefined,
    len: usize = 0,
    /// What came after `ESC` and `introducer`, while it may still be typed text.
    held: [max_held_bytes + 1]u8 = undefined, // and an `ESC`
    held_len: usize = 0,
    /// Set: `held` was typed, and is still to be decoded from here on.
    replay_at: ?usize = null,
    introducer: u8 = undefined,
    string_len: usize = 0,
    /// The string is a reply, not typed text.
    known: bool = false,

    /// `csi` holds the bytes after `ESC [` in `buf`; `skip` drops a sequence that is too long;
    /// `mouse` drops the three bytes of a mouse report; `string_esc` is `string` after an `ESC`;
    /// `utf8` holds the start of a character; `paste` a part of the end marker.
    const State = enum { ground, esc, csi, ss3, skip, mouse, string, string_esc, utf8, paste };

    /// The next event of `in`, which loses the bytes it used. Null: all of `in` is used.
    pub fn next(d: *Decoder, in: *[]const u8) ?Event {
        return d.replay() orelse d.decode(in);
    }

    /// What the next event of `in` is, or the first one after line breaks. Uses up nothing.
    pub fn textFollows(d: *const Decoder, in: []const u8) Follows {
        var peek = d.*;
        var rest = in;
        while (peek.next(&rest)) |ev| {
            if (ev != .key) return .other;
            if (!ev.key.breaksLine()) return if (ev.key.code == .char and !ev.key.ctrl and !ev.key.alt) .text else .other;
        }
        return .nothing;
    }

    /// The next event of held bytes that were typed. They hold no sequence, except that the last
    /// one can be an `ESC` that starts one.
    fn replay(d: *Decoder) ?Event {
        const at = d.replay_at orelse return null;
        var rest: []const u8 = d.held[at..d.held_len];
        const e = d.decode(&rest);
        d.replay_at = if (rest.len > 0) d.held_len - rest.len else null;
        return e;
    }

    fn decode(d: *Decoder, in: *[]const u8) ?Event {
        while (in.len > 0) {
            if (d.state == .paste) {
                if (d.pasteEvent(in)) |e| return e;
                continue;
            }
            const b = in.*[0];
            in.* = in.*[1..];
            switch (d.state) {
                .ground => if (d.ground(b, false)) |k| return .{ .key = k },
                .esc => switch (b) {
                    0x1b => return .{ .key = .{ .code = .esc } }, // the second one may start a sequence
                    '[' => d.begin(.csi),
                    'O' => d.begin(.ss3),
                    ']', 'P', '_', '^', 'X' => {
                        d.state = .string;
                        d.introducer = b;
                        d.held_len = 0;
                        d.string_len = 0;
                        d.known = false;
                    },
                    else => {
                        d.state = .ground;
                        if (d.ground(b, true)) |k| return .{ .key = k };
                    },
                },
                .ss3 => {
                    d.state = .ground;
                    if (b < 0x20 or b >= 0x7f) d.again(in) else if (if (b == 'M') .enter else finalKey(b)) |c| return .{ .key = .{ .code = c } };
                },
                .csi, .skip => switch (b) {
                    0x20...0x3f => {
                        if (d.len == d.buf.len) d.state = .skip;
                        if (d.state == .skip) continue;
                        d.buf[d.len] = b;
                        d.len += 1;
                    },
                    0x40...0x7e => {
                        const known = d.state == .csi;
                        d.state = .ground;
                        if (!known) continue;
                        if (b == '~' and std.mem.eql(u8, d.buf[0..d.len], "200")) {
                            d.begin(.paste);
                            return .paste_start;
                        }
                        if (b == 'M' and d.len == 0) {
                            d.begin(.mouse);
                            continue;
                        }
                        if (csiKey(d.buf[0..d.len], b)) |k| return .{ .key = k };
                    },
                    // Cut off by something else.
                    else => {
                        d.state = .ground;
                        d.again(in);
                    },
                },
                .mouse => {
                    d.len += 1;
                    if (b < 0x20 or d.len == 3) d.state = .ground;
                    if (b < 0x20) d.again(in); // not part of a report
                },
                .string, .string_esc => if (d.stringByte(b, in)) |e| return e,
                .utf8 => {
                    if (b & 0xc0 != 0x80) {
                        d.state = .ground;
                        d.again(in);
                        continue;
                    }
                    d.buf[d.len] = b;
                    d.len += 1;
                    const need = std.unicode.utf8ByteSequenceLength(d.buf[0]) catch unreachable;
                    if (d.len < need) continue;
                    d.state = .ground;
                    const cp = std.unicode.utf8Decode(d.buf[0..need]) catch continue;
                    if (cp >= 0xa0) return .{ .key = .{ .code = .{ .char = cp } } };
                },
                .paste => unreachable,
            }
        }
        return null;
    }

    /// An `ESC`, or what may be typed text after it, waits for its next byte. After a `flush`:
    /// there is more to flush.
    pub fn escPending(d: *const Decoder) bool {
        return d.replay_at != null or d.state == .esc or (d.inString() and !d.known);
    }

    /// Between `paste_start` and `paste_end`.
    pub fn pasting(d: *const Decoder) bool {
        return d.state == .paste;
    }

    /// No byte came for `esc_wait_ms`: a waiting `ESC` is the Esc key, and a string that does
    /// not look like a reply was typed. That can be several events: one for each call, while
    /// `escPending`. `next` gives those that are left as well, before it looks at its input.
    pub fn flush(d: *Decoder) ?Event {
        if (d.replay()) |e| return e;
        if (d.inString() and !d.known) return d.typed();
        if (d.state != .esc) return null;
        d.state = .ground;
        return .{ .key = .{ .code = .esc } };
    }

    /// Leaves a paste whose end marker does not come; what follows counts as typed. Returns the
    /// last piece of the paste when bytes were held back as a possible marker. There is no
    /// `paste_end`.
    pub fn abandonPaste(d: *Decoder) ?Event {
        if (d.state != .paste) return null;
        const held = paste_end_marker[0..d.len];
        d.begin(.ground);
        return if (held.len > 0) .{ .paste = held } else null;
    }

    fn inString(d: *const Decoder) bool {
        return d.state == .string or d.state == .string_esc;
    }

    fn stringByte(d: *Decoder, b: u8, in: *[]const u8) ?Event {
        const after_esc = d.state == .string_esc;
        // An empty one is no reply but two keys.
        if (d.string_len > 0 and b == @as(u8, if (after_esc) '\\' else 0x07)) {
            d.state = .ground;
            return null;
        }
        if (!after_esc and b == 0x1b) {
            d.state = .string_esc;
            if (!d.known) d.hold(b);
            return null;
        }
        const limit: usize = if (d.known) max_string_bytes else max_held_bytes;
        if (!after_esc and b >= 0x20 and b != 0x7f and d.string_len < limit) {
            d.string_len += 1;
            if (d.known) return null;
            d.hold(b);
            d.known = isReply(d.introducer, d.held[0..d.held_len]);
            return null;
        }
        // Cut off by something else, or too long.
        d.again(in);
        if (!d.known) return d.typed();
        d.state = if (after_esc) .esc else .ground;
        return null;
    }

    fn hold(d: *Decoder, b: u8) void {
        d.held[d.held_len] = b;
        d.held_len += 1;
    }

    /// The string was no string: returns its first key, and leaves the others to `replay`.
    fn typed(d: *Decoder) Event {
        d.state = .ground;
        if (d.held_len > 0) d.replay_at = 0;
        return .{ .key = .{ .code = .{ .char = d.introducer }, .alt = true } };
    }

    fn begin(d: *Decoder, state: State) void {
        d.state = state;
        d.len = 0;
    }

    /// Gives the last byte back, for the new state to judge.
    fn again(_: *Decoder, in: *[]const u8) void {
        in.* = (in.ptr - 1)[0 .. in.len + 1];
    }

    fn ground(d: *Decoder, b: u8, alt: bool) ?Key {
        switch (b) {
            0x1b => d.state = .esc,
            '\r' => return .{ .code = .enter, .alt = alt },
            '\t' => return .{ .code = .tab, .alt = alt },
            0x08, 0x7f => return .{ .code = .backspace, .alt = alt },
            0x00...0x07, '\n', 0x0b, 0x0c, 0x0e...0x1a => return .{ .code = .{ .char = @as(u21, b) + 0x60 }, .ctrl = true, .alt = alt },
            0x1c...0x1f => {},
            0x20...0x7e => return .{ .code = .{ .char = b }, .alt = alt },
            else => {
                const n = std.unicode.utf8ByteSequenceLength(b) catch return null;
                std.debug.assert(n > 1);
                d.begin(.utf8);
                d.buf[0] = b;
                d.len = 1;
            },
        }
        return null;
    }

    fn pasteEvent(d: *Decoder, in: *[]const u8) ?Event {
        const bytes = in.*;
        if (d.len == 0) {
            const esc = std.mem.indexOfScalar(u8, bytes, 0x1b) orelse bytes.len;
            in.* = bytes[esc..];
            if (esc > 0) return .{ .paste = bytes[0..esc] };
        }
        while (in.len > 0 and d.len < paste_end_marker.len and in.*[0] == paste_end_marker[d.len]) {
            d.len += 1;
            in.* = in.*[1..];
        }
        if (d.len == paste_end_marker.len) {
            d.begin(.ground);
            return .paste_end;
        }
        if (in.len == 0) return null;
        // Not the marker after all: what was held back is text.
        const held = paste_end_marker[0..d.len];
        d.len = 0;
        return .{ .paste = held };
    }
};

/// Whether a string that starts like this is a reply. True only at the byte that decides it.
fn isReply(introducer: u8, start: []const u8) bool {
    switch (introducer) {
        // A number and `;`: colours, the clipboard.
        ']' => {
            const digits = std.mem.indexOfNone(u8, start, "0123456789") orelse return false;
            return digits > 0 and start[digits] == ';';
        },
        // Numbers, then: settings, termcap, version, terminal id.
        'P' => {
            const rest = std.mem.trimStart(u8, start, "0123456789;");
            for ([_][]const u8{ "$r", "+r", ">|", "!|" }) |kind| if (std.mem.eql(u8, rest, kind)) return true;
            return false;
        },
        // Kitty graphics.
        '_' => return std.mem.eql(u8, start, "Gi="),
        else => return false,
    }
}

fn finalKey(b: u8) ?Code {
    return switch (b) {
        'A' => .up,
        'B' => .down,
        'C' => .right,
        'D' => .left,
        'H' => .home,
        'F' => .end,
        else => null,
    };
}

fn csiKey(params: []const u8, final: u8) ?Key {
    var nums: [3]u32 = @splat(0);
    var it = std.mem.splitScalar(u8, params, ';');
    var n: usize = 0;
    while (it.next()) |p| : (n += 1) {
        if (n == nums.len) return null;
        // `1:3` (kitty) carries an event type after the modifiers: 3 is the release of a key.
        const colon = std.mem.indexOfScalar(u8, p, ':') orelse p.len;
        if (n == 1 and std.mem.eql(u8, p[colon..], ":3")) return null;
        const num = p[0..colon];
        nums[n] = if (num.len == 0) 0 else std.fmt.parseInt(u32, num, 10) catch return null;
    }
    const code: Code = switch (final) {
        'Z' => {
            if (withModifiers(.tab, nums[1]) == null) return null;
            return .{ .code = .tab, .shift = true };
        },
        'u' => codeOf(nums[0]) orelse return null,
        '~' => switch (nums[0]) {
            1, 7 => .home,
            4, 8 => .end,
            3 => .delete,
            5 => .page_up,
            6 => .page_down,
            27 => {
                // xterm's modifyOtherKeys: 27 ; modifiers ; character ~
                const code = codeOf(nums[2]) orelse return null;
                return withModifiers(code, nums[1]);
            },
            else => return null,
        },
        else => finalKey(final) orelse return null,
    };
    return withModifiers(code, nums[1]);
}

fn codeOf(cp: u32) ?Code {
    return switch (cp) {
        13, 57414 => .enter,
        9 => .tab,
        27 => .esc,
        8, 127 => .backspace,
        0x20...0x7e => .{ .char = @intCast(cp) },
        // Private use: keys cx does not know.
        0xe000...57413, 57415...0xf8ff => null,
        else => if (cp >= 0xa0 and cp <= 0x10ffff and std.unicode.utf8ValidCodepoint(@intCast(cp))) .{ .char = @intCast(cp) } else null,
    };
}

/// Null with Super, Hyper or Meta, which cx does not use. Caps lock and num lock are ignored.
fn withModifiers(code: Code, param: u32) ?Key {
    const bits = if (param == 0) 0 else param - 1;
    if (bits & (8 | 16 | 32) != 0) return null;
    return .{ .code = code, .shift = bits & 1 != 0, .alt = bits & 2 != 0, .ctrl = bits & 4 != 0 };
}

// ---------------------------------------------------------------- tests

/// The events of `pieces` as text, with neighbouring paste pieces joined.
fn trace(gpa: std.mem.Allocator, pieces: []const []const u8) ![]u8 {
    var out: std.Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    var d: Decoder = .{};
    var in_paste = false;
    for (pieces) |p| {
        var in = p;
        while (d.next(&in)) |e| try show(&out.writer, e, &in_paste);
    }
    while (d.flush()) |e| try show(&out.writer, e, &in_paste);
    return out.toOwnedSlice();
}

fn show(w: *std.Io.Writer, e: Event, in_paste: *bool) !void {
    switch (e) {
        .paste_start => in_paste.* = true,
        .paste_end => in_paste.* = false,
        else => {},
    }
    switch (e) {
        .paste_start => try w.writeAll("<"),
        .paste => |t| try w.writeAll(t),
        .paste_end => try w.writeAll("> "),
        .key => |k| {
            if (in_paste.*) return error.KeyInsidePaste;
            if (k.ctrl) try w.writeAll("C-");
            if (k.alt) try w.writeAll("A-");
            if (k.shift) try w.writeAll("S-");
            switch (k.code) {
                .char => |c| try w.print("{u} ", .{c}),
                else => try w.print("{t} ", .{k.code}),
            }
        },
    }
}

test "R24, R25: sequences, whole and cut anywhere" {
    const gpa = std.testing.allocator;
    const cases = [_][2][]const u8{
        .{ "aé日", "a é 日 " },
        .{ "\r\n\t\x7f\x08", "enter C-j tab backspace backspace " },
        .{ "\x01\x03\x1a", "C-a C-c C-z " },
        .{ "\x1b[A\x1b[B\x1bOC\x1bOD", "up down right left " },
        .{ "\x1b[1;5C\x1b[1;3D\x1b[3~\x1b[1~\x1bOF", "C-right A-left delete home end " },
        .{ "\x1bb\x1b\r\x1b\x7f", "A-b A-enter A-backspace " },
        .{ "\x1b[13;2u\x1b[27;2;13~\x1b[97;5u", "S-enter S-enter C-a " },
        .{ "\x1b[Z\x1b[5~\x1b[99~\x1b[?1;2cx", "S-tab page_up x " },
        .{ "\x1b", "esc " },
        .{ "\x1b\x1b", "esc esc " },
        .{ "\x1b[200~a\ny\x1b[A\x1b\x1b[201~y", "<a\ny\x1b[A\x1b> y " },
        .{ "\x1b[31\rx\xffy\xe6z", "enter x y z " },
        // M ends an old-style mouse report of three more bytes, and is keypad Enter after SS3.
        .{ "\x1bOM\x1b[M yyx\x1b[M !\r\x1b[M\xff\xfe\x7fz\x1b[32;1;2Mw", "enter x enter z w " },
        // Replies to questions about colours, versions and settings, and other strings.
        .{ "a\x1b]11;rgb:1e1e/1e1e/1e1e\x07b\x1b]10;?\x1b\\c", "a b c " },
        .{ "\x1bP>|xterm(380)\x1b\\a\x1bP1$r0m\x1b\\b\x1b_Gi=1;OK\x1b\\c\x1b^x\x1b\\d\x1bXé\x1b\\e\x1b]lt\x1b\\f", "a b c d e f " },
        // Something else cuts a reply off.
        .{ "\x1b]11;rgb\rx\x1b]11;a\x1b[Ay\x1b]11;a\x1bb", "enter x up y A-b " },
        // Alt and a character that could start a string, then typing.
        .{ "\x1b]hé\r\x1bP\x1b_\x1b^1\x1b[A\x1bX", "A-] h é enter A-P A-_ A-^ 1 up A-X " },
        .{ "\x1b]\x07\x1b]\x1b\\\x1b]12\x7f", "A-] C-g A-] A-\\ A-] 1 2 backspace " },
        // Kitty: releases, Super, Hyper and Meta; caps lock and num lock do not matter.
        .{ "\x1b[97;1:1u\x1b[97;1:2u\x1b[97;1:3u\x1b[1;1:3A\x1b[3;5:3~\x1b[1;1:3Z\x1b[57414;1:3u", "a a " },
        .{ "\x1b[99;9u\x1b[99;17u\x1b[99;33u\x1b[1;9A\x1b[27;9;99~\x1b[99;65u\x1b[99;133u\x1b[99;193:1u", "c C-c c " },
        .{ "\x1b[" ++ @as([40]u8, @splat('1')) ++ "~x", "x " },
    };
    for (cases) |c| {
        errdefer std.debug.print("input: {any}\n", .{c[0]});
        const whole = try trace(gpa, &.{c[0]});
        defer gpa.free(whole);
        try std.testing.expectEqualStrings(c[1], whole);
        for (0..c[0].len + 1) |cut| {
            const parts = try trace(gpa, &.{ c[0][0..cut], c[0][cut..] });
            defer gpa.free(parts);
            try std.testing.expectEqualStrings(c[1], parts);
        }
    }
}

test "only a lone ESC is flushed" {
    var d: Decoder = .{};
    var in: []const u8 = "\x1b[20";
    try std.testing.expect(d.next(&in) == null);
    try std.testing.expect(!d.escPending() and d.flush() == null);
    in = "0~y";
    try std.testing.expect(d.next(&in).? == .paste_start and d.pasting());
    try std.testing.expectEqualStrings("y", d.next(&in).?.paste);
}

test "typed Alt-] loses no text, however fast the rest comes" {
    // A pause after every byte, and only after the first two.
    for ([_]usize{ 1, 100 }) |after| {
        var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
        defer out.deinit();
        var d: Decoder = .{};
        var in_paste = false;
        var rest: []const u8 = "\x1b]11;é";
        while (rest.len > 0) {
            // The two bytes of Alt-] come together.
            const n = @min(rest.len, if (rest[0] == 0x1b) 2 else after);
            var in = rest[0..n];
            rest = rest[n..];
            while (d.next(&in)) |e| try show(&out.writer, e, &in_paste);
            while (d.escPending()) try show(&out.writer, d.flush().?, &in_paste);
            try std.testing.expect(d.flush() == null);
        }
        try std.testing.expectEqualStrings("A-] 1 1 ; é ", out.written());
    }
    // A pause in the middle of what may still be typed: everything comes out, in order, also
    // when the next input is there before all of it is out.
    var d: Decoder = .{};
    var in: []const u8 = "\x1b]ab";
    try std.testing.expect(d.next(&in) == null and d.escPending());
    try std.testing.expect(d.flush().?.key.code.char == ']' and d.escPending());
    in = "c";
    for ("abc") |c| try std.testing.expectEqual(@as(u21, c), d.next(&in).?.key.code.char);
    try std.testing.expect(d.next(&in) == null and !d.escPending());
}

test "a reply survives a pause, and one without an end does not swallow typing for ever" {
    var d: Decoder = .{};
    for ([_][]const u8{ "\x1b]11;rgb:1e", "1e/00\x1b", "\\" }) |piece| {
        var in = piece;
        try std.testing.expect(d.next(&in) == null);
        try std.testing.expect(!d.escPending() and d.flush() == null);
    }
    const gpa = std.testing.allocator;
    const known = try trace(gpa, &.{"\x1b]11;" ++ @as([max_string_bytes]u8, @splat('x')) ++ "\ry"});
    defer gpa.free(known);
    try std.testing.expectEqualStrings("x x x enter y ", known);
    const typed = try trace(gpa, &.{"\x1b]" ++ @as([max_held_bytes + 10]u8, @splat('x')) ++ "\x07"});
    defer gpa.free(typed);
    try std.testing.expectEqualStrings("A-] " ++ @as([2 * (max_held_bytes + 10)]u8, @bitCast(@as([max_held_bytes + 10][2]u8, @splat("x ".*)))) ++ "C-g ", typed);
}

test "abandonPaste ends a paste without its marker" {
    var d: Decoder = .{};
    try std.testing.expect(d.abandonPaste() == null);
    for ([_]usize{ 0, 1, 5 }) |held| {
        var in: []const u8 = "\x1b[200~text";
        try std.testing.expect(d.next(&in).? == .paste_start);
        try std.testing.expectEqualStrings("text", d.next(&in).?.paste);
        in = paste_end_marker[0..held];
        try std.testing.expect(d.next(&in) == null and d.pasting());
        if (d.abandonPaste()) |e| try std.testing.expectEqualStrings(paste_end_marker[0..held], e.paste) else try std.testing.expectEqual(0, held);
        try std.testing.expect(!d.pasting() and !d.escPending());
        // A marker that comes late means nothing.
        in = "a" ++ paste_end_marker ++ "b";
        try std.testing.expect(d.next(&in).?.key.code.char == 'a');
        try std.testing.expect(d.next(&in).?.key.code.char == 'b');
    }
}

test "fuzz: key_decode" {
    const Probe = struct {
        fn run(_: void, smith: *std.testing.Smith) !void {
            var buf: [512]u8 = undefined;
            const in = buf[0..smith.slice(&buf)];
            const gpa = std.testing.allocator;
            const whole = try trace(gpa, &.{in});
            defer gpa.free(whole);
            var pieces: [512][]const u8 = undefined;
            for (in, 0..) |*b, i| pieces[i] = b[0..1];
            const bytes = try trace(gpa, pieces[0..in.len]);
            defer gpa.free(bytes);
            try std.testing.expectEqualStrings(whole, bytes);
        }
    };
    try std.testing.fuzz({}, Probe.run, .{ .corpus = &(@import("fuzz_seed").slices(.{
        "\x1b[200~x\x1b[201~",    "\x1b[1;5C\x1bOA",
        "\x1b[27;2;13~é",
        "\x1b\x1b[\x1b[A",        "\x1b]11;rgb:1/2/3\x1b\\x\x1b]a\r",
        "\x1bP>|x\x07\x1b[M yyz",
    }) ++ @import("fuzz_corpus").key_decode.*) });
}

test "R15: whether text comes right behind a key" {
    for ([_]struct { []const u8, Follows }{
        .{ "y", .nothing },       .{ "yes", .text },       .{ "y\r", .nothing },   .{ "y\x1b", .nothing },  .{ "y\x1b[A", .other }, .{ "y\x03e", .other },
        .{ "yé", .text },
        .{ "y\xc3", .nothing },   .{ "y\rrest", .text },   .{ "y\nrest", .text },  .{ "y\r\nrest", .text }, .{ "y\n", .nothing },   .{ "y\x1b[200~a", .other },
        .{ "y\r\x1b[A", .other }, .{ "y\r\x03e", .other }, .{ "y\x1b[Is", .text }, .{ "y\x1be", .other },
    }) |c| {
        errdefer std.debug.print("{x}\n", .{c[0]});
        var d: Decoder = .{};
        var left = c[0];
        try std.testing.expectEqual(@as(u21, 'y'), d.next(&left).?.key.code.char);
        const before = left;
        try std.testing.expectEqual(c[1], d.textFollows(left));
        try std.testing.expectEqual(before.ptr, left.ptr);
    }
}
