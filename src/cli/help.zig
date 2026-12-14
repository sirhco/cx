const std = @import("std");
const build_options = @import("build_options");

pub const version = build_options.version;

pub const text =
    \\cx - a lightweight agentic coding harness
    \\
    \\Usage:
    \\  cx [-c | -r <id>] [--model <p/m>] [--mode <mode>]
    \\                                Open the interactive UI
    \\  cx ask [options] "<prompt>"   Run one headless turn
    \\  cx auth login <provider>      Sign in (chatgpt, copilot, google-cloud) or store an API key
    \\  cx auth list                  List stored credentials
    \\  cx auth logout <provider>     Remove a stored credential
    \\  cx --version                  Print the version
    \\  cx --help                     Print this help
    \\
    \\ask options (--model, --mode, -c and -r also without ask):
    \\  --json            Emit NDJSON events
    \\  --model <p/m>     provider/model, e.g. anthropic/claude-sonnet-5-5
    \\  --mode <mode>     What runs without asking: ask, accept-edits, auto or full-access
    \\  --yes             Run what would ask, but nothing dangerous and no secret files
    \\  -c, --continue    Continue the newest session in this project
    \\  -r, --resume <id> Continue the given session
    \\
    \\In the UI, /mode changes the mode and /permissions lists what is allowed.
    \\
;

test "help names every M1a subcommand" {
    for ([_][]const u8{ "cx ask", "cx auth login", "cx auth list", "cx auth logout", "--yes", "--mode", "/mode", "/permissions", "--json", "--continue", "--resume" }) |needle| {
        try std.testing.expect(std.mem.indexOf(u8, text, needle) != null);
    }
}

test "version is semver" {
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, version, "."));
}

test "the --model example is in the built-in model table" {
    const models = @import("../gateway/gateway.zig").models;
    const tag = "e.g. ";
    const at = std.mem.indexOf(u8, text, tag).? + tag.len;
    const end = std.mem.indexOfScalarPos(u8, text, at, '\n').?;
    const ref = try models.splitRef(text[at..end]);
    for (models.table) |m| {
        if (std.mem.eql(u8, m.provider, ref.provider) and std.mem.eql(u8, m.id, ref.model)) return;
    }
    return error.ExampleModelNotInTable;
}
