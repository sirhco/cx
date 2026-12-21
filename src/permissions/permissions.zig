//! Permissions front door: may a tool call run, must the user be asked, or is it refused?
const std = @import("std");
const types = @import("types.zig");
pub const command = @import("command.zig");
pub const danger = @import("danger.zig");
pub const decide = @import("decide.zig");
pub const git_repo = @import("git_repo.zig");
pub const patterns = @import("patterns.zig");
pub const read_only = @import("read_only.zig");
pub const suggest = @import("suggest.zig");
pub const resolve = @import("resolve.zig");
pub const resolveRules = resolve.resolveRules;
pub const State = @import("state.zig").State;
pub const Scope = @import("state.zig").Scope;
pub const storeErrorText = @import("store.zig").errorText;
pub const Effect = types.Effect;
pub const Decision = types.Decision;
pub const Mode = types.Mode;
pub const Rule = types.Rule;
pub const RuleTool = types.Tool;
pub const Approval = types.Approval;
pub const Target = types.Target;
pub const max_rules = types.max_rules;
pub const max_pattern_bytes = types.max_pattern_bytes;

test {
    std.testing.refAllDecls(@This());
    _ = @import("command_lex.zig");
    _ = @import("store.zig");
    _ = @import("globs.zig");
    _ = @import("logic_test.zig");
    _ = @import("permissions_fuzz.zig");
    _ = @import("resolve.zig");
}
