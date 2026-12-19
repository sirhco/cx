const std = @import("std");
pub const jsonc = @import("jsonc.zig");
pub const schema = @import("schema.zig");
const types = @import("types.zig");
const load_mod = @import("load.zig");

pub const Config = types.Config;
pub const ProviderConfig = types.ProviderConfig;
pub const Compaction = types.Compaction;
pub const ConfigError = load_mod.ConfigError;
pub const Loaded = load_mod.Loaded;
pub const load = load_mod.load;
pub const lastError = load_mod.lastError;
pub const mergeValues = load_mod.mergeValues;
pub const sanitizeProject = load_mod.sanitizeProject;
pub const hook_rules = @import("hook_rules.zig");
pub const Hook = hook_rules.Hook;
pub const HookEvent = hook_rules.Event;
pub const mcp_rules = @import("mcp_rules.zig");
pub const McpServer = mcp_rules.Server;
pub const agent_rules = @import("agent_rules.zig");
pub const lsp_rules = @import("lsp_rules.zig");
pub const workflow_rules = @import("workflow_rules.zig");
pub const Workflow = types.Workflow;

test {
    std.testing.refAllDecls(@This());
    _ = @import("jsonc.zig");
    _ = @import("types.zig");
    _ = @import("load.zig");
    _ = @import("permission_rules.zig");
    _ = @import("hook_rules.zig");
    _ = @import("mcp_rules.zig");
    _ = @import("agent_rules.zig");
    _ = @import("lsp_rules.zig");
    _ = @import("workflow_rules.zig");
    _ = @import("keys.zig");
    _ = @import("schema.zig");
}
