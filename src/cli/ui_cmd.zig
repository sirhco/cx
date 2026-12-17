//! `cx` without a subcommand: its options and the check for a terminal.
const std = @import("std");
const permissions = @import("../permissions/permissions.zig");
const ui = @import("../ui/ui.zig");

pub const Args = struct {
    cont: bool = false,
    resume_id: ?[]const u8 = null,
    model: ?[]const u8 = null,
    mode: ?permissions.Mode = null,
    agent: ?[]const u8 = null,
};

pub const ParseError = error{ MissingValue, UnknownOption, ConflictingOptions, UnknownMode };

/// `first` and `rest` are the whole command line after `cx`.
pub fn parse(first: []const u8, rest: []const []const u8) ParseError!Args {
    var a: Args = .{};
    var arg: ?[]const u8 = first;
    var i: usize = 0;
    while (arg) |x| : (arg = next(rest, &i)) {
        if (is(x, "-c", "--continue")) {
            a.cont = true;
        } else if (is(x, "-r", "--resume")) {
            a.resume_id = next(rest, &i) orelse return error.MissingValue;
        } else if (is(x, "--model", "--model")) {
            a.model = next(rest, &i) orelse return error.MissingValue;
        } else if (is(x, "--mode", "--mode")) {
            a.mode = permissions.Mode.parse(next(rest, &i) orelse return error.MissingValue) orelse return error.UnknownMode;
        } else if (is(x, "--agent", "--agent")) {
            a.agent = next(rest, &i) orelse return error.MissingValue;
        } else return error.UnknownOption;
    }
    if (a.cont and a.resume_id != null) return error.ConflictingOptions;
    return a;
}

pub fn errorText(e: ParseError) []const u8 {
    return switch (e) {
        error.MissingValue => "--model, --mode, --agent and --resume need a value",
        error.UnknownOption => "unknown option. Run cx --help.",
        error.UnknownMode => "--mode must be ask, accept-edits, auto or full-access",
        error.ConflictingOptions => "use --continue or --resume, not both",
    };
}

fn is(arg: []const u8, short: []const u8, long: []const u8) bool {
    return std.mem.eql(u8, arg, short) or std.mem.eql(u8, arg, long);
}

fn next(rest: []const []const u8, i: *usize) ?[]const u8 {
    if (i.* == rest.len) return null;
    defer i.* += 1;
    return rest[i.*];
}

pub fn usable(init: std.process.Init) bool {
    return ui.tty.usable(init.io, init.environ_map);
}

pub fn run(init: std.process.Init, a: Args) !u8 {
    var buf: [1024]u8 = undefined;
    var err = std.Io.File.stderr().writerStreaming(init.io, &buf);
    defer err.interface.flush() catch {};
    return ui.run(.{
        .gpa = init.gpa,
        .io = init.io,
        .env = init.environ_map,
        .err_is_terminal = std.Io.File.stderr().isTty(init.io) catch false,
        .cont = a.cont,
        .resume_id = a.resume_id,
        .model = a.model,
        .mode = a.mode,
        .agent = a.agent,
    }, &err.interface);
}

test "R2: options of the UI" {
    const a = try parse("--model", &.{ "p/m", "-r", "abc" });
    try std.testing.expectEqualStrings("p/m", a.model.?);
    try std.testing.expectEqualStrings("abc", a.resume_id.?);
    try std.testing.expect((try parse("-c", &.{})).cont);
    try std.testing.expectError(error.MissingValue, parse("-r", &.{}));
    try std.testing.expectError(error.ConflictingOptions, parse("-c", &.{ "-r", "x" }));
    try std.testing.expectError(error.UnknownOption, parse("--yes", &.{}));
    try std.testing.expectError(error.UnknownOption, parse("-c", &.{"hello"}));
    try std.testing.expectEqualStrings("plan", (try parse("--agent", &.{"plan"})).agent.?);
    try std.testing.expectError(error.MissingValue, parse("-c", &.{"--agent"}));
}

test "R3: --mode of the UI" {
    for (permissions.Mode.names) |n| try std.testing.expectEqualStrings(n, (try parse("--mode", &.{ n, "-c" })).mode.?.name());
    try std.testing.expectEqual(null, (try parse("-c", &.{})).mode);
    for ([_][]const u8{ "", "nope", "full_access", "Auto", "-c" }) |n| try std.testing.expectError(error.UnknownMode, parse("--mode", &.{n}));
    try std.testing.expectError(error.MissingValue, parse("-c", &.{"--mode"}));
    for (permissions.Mode.names) |n| try std.testing.expect(std.mem.indexOf(u8, errorText(error.UnknownMode), n) != null);
}
