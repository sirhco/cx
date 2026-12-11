const std = @import("std");
const build_options = @import("build_options");

pub const version = build_options.version;

pub const text =
    \\cx - a lightweight agentic coding harness
    \\
    \\Usage:
    \\  cx ask [options] "<prompt>"   Run one headless turn
    \\  cx auth login <provider>      Sign in (google-cloud) or store an API key
    \\  cx auth list                  List stored credentials
    \\  cx auth logout <provider>     Remove a stored credential
    \\  cx --version                  Print the version
    \\  cx --help                     Print this help
    \\
    \\ask options:
    \\  --json            Emit NDJSON events
    \\  --model <p/m>     provider/model, e.g. anthropic/claude-sonnet-4-5
    \\  --yes             Approve every permission prompt for this run
    \\  -c, --continue    Continue the newest session in this project
    \\  -r, --resume <id> Continue the given session
    \\
;

test "help names every M1a subcommand" {
    for ([_][]const u8{ "cx ask", "cx auth login", "cx auth list", "cx auth logout", "--yes", "--json", "--continue", "--resume" }) |needle| {
        try std.testing.expect(std.mem.indexOf(u8, text, needle) != null);
    }
}

test "version is semver" {
    try std.testing.expectEqual(@as(usize, 2), std.mem.count(u8, version, "."));
}
