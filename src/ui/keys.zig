//! Turns terminal input into keys and pastes. A sequence may arrive in any number of pieces;
//! the result does not depend on where it was cut. Bytes that mean nothing to cx are dropped.
//!
//! An `ESC` byte alone can be the Esc key or the start of a sequence: after `esc_wait_ms`
//! without another byte, the caller calls `flush`. Every longer sequence waits for its end,
//! because a paste marker that was cut must never turn into typed keys.
const std = @import("std");

pub const esc_wait_ms = 25;
/// Longer sequences are dropped whole.
pub const max_sequence_bytes = 32;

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
};

pub const Event = union(enum) {
    key: Key,
    paste_start,
    /// Raw bytes, valid until the next call. A paste can come in many of them.
    paste: []const u8,
    paste_end,
};

const paste_end_marker = "\x1b[201~";

pub const Decoder = struct {
    state: State = .ground,
    buf: [max_sequence_bytes]u8 = undefined,
    len: usize = 0,

    /// `csi` holds the bytes after `ESC [` in `buf`; `skip` drops a sequence that is too long;
    /// `utf8` holds the start of a character; `paste` a part of the end marker.
    const State = enum { ground, esc, csi, ss3, skip, utf8, paste };

    /// The next event of `in`, which loses the bytes it used. Null: all of `in` is used.
    pub fn next(d: *Decoder, in: *[]const u8) ?Event {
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
                    else => {
                        d.state = .ground;
                        if (d.ground(b, true)) |k| return .{ .key = k };
                    },
                },
                .ss3 => {
                    d.state = .ground;
                    if (b < 0x20 or b >= 0x7f) d.again(in) else if (finalKey(b)) |c| return .{ .key = .{ .code = c } };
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
                        if (csiKey(d.buf[0..d.len], b)) |k| return .{ .key = k };
                    },
                    // Cut off by something else.
                    else => {
                        d.state = .ground;
                        d.again(in);
                    },
                },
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

    /// An `ESC` waits for its next byte.
    pub fn escPending(d: *const Decoder) bool {
        return d.state == .esc;
    }

    /// Between `paste_start` and `paste_end`.
    pub fn pasting(d: *const Decoder) bool {
        return d.state == .paste;
    }

    /// No byte came for `esc_wait_ms`: a waiting `ESC` is the Esc key.
    pub fn flush(d: *Decoder) ?Event {
        if (d.state != .esc) return null;
        d.state = .ground;
        return .{ .key = .{ .code = .esc } };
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

fn finalKey(b: u8) ?Code {
    return switch (b) {
        'A' => .up,
        'B' => .down,
        'C' => .right,
        'D' => .left,
        'H' => .home,
        'F' => .end,
        'M' => .enter,
        else => null,
    };
}

fn csiKey(params: []const u8, final: u8) ?Key {
    var nums: [3]u32 = @splat(0);
    var it = std.mem.splitScalar(u8, params, ';');
    var n: usize = 0;
    while (it.next()) |p| : (n += 1) {
        if (n == nums.len) return null;
        // `1:3` (kitty) carries an event type after the number.
        const num = p[0 .. std.mem.indexOfScalar(u8, p, ':') orelse p.len];
        nums[n] = if (num.len == 0) 0 else std.fmt.parseInt(u32, num, 10) catch return null;
    }
    const code: Code = switch (final) {
        'Z' => return .{ .code = .tab, .shift = true },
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

fn withModifiers(code: Code, param: u32) Key {
    const bits = if (param == 0) 0 else param - 1;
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
    if (d.flush()) |e| try show(&out.writer, e, &in_paste);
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
        "\x1b[200~x\x1b[201~", "\x1b[1;5C\x1bOA",
        "\x1b[27;2;13~é",
        "\x1b\x1b[\x1b[A",
    }) ++ @import("fuzz_corpus").key_decode.*) });
}
