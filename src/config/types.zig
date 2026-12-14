const std = @import("std");

pub const ProviderConfig = struct {
    baseURL: ?[]const u8 = null,
    apiKey: ?[]const u8 = null,
    project: ?[]const u8 = null,
    location: ?[]const u8 = null,
    models: ?[]const []const u8 = null,
    headers: ?std.json.ArrayHashMap([]const u8) = null,
};

pub const ToolOutput = struct {
    max_bytes: usize = 32768,
};

pub const Retry = struct {
    budget_ms: u64 = 300000,
};

pub const Timeouts = struct {
    connect_ms: u64 = 30000,
    idle_ms: u64 = 120000,
};

pub const WebFetch = struct {
    allow_private: bool = false,
};

pub const Config = struct {
    /// "provider/model"
    model: ?[]const u8 = null,
    provider: std.json.ArrayHashMap(ProviderConfig) = .{},
    /// Instruction files for the system prompt. After loading, entries from the user's
    /// layers are absolute and entries from project layers are relative to the root
    /// (absolute ones are stripped there); `agent.prompt` relies on this split.
    instructions: []const []const u8 = &.{},
    max_steps: u32 = 200,
    tool_output: ToolOutput = .{},
    retry: Retry = .{},
    timeouts: Timeouts = .{},
    web_fetch: WebFetch = .{},
    /// One of `permissions.Mode.names`. Only from the user's layers.
    permission_mode: ?[]const u8 = null,
    /// For the schema only. Always empty after loading: the rules are in `Loaded`, where the
    /// user's and the project's are apart.
    permissions: []const PermissionRule = &.{},

    /// What the types do not say, for the schema.
    pub const schema_more = struct {
        pub const permission_mode = "\"enum\":[\"" ++ modes[0] ++ "\",\"" ++ modes[1] ++ "\",\"" ++ modes[2] ++ "\",\"" ++ modes[3] ++ "\"]";
        pub const permissions = std.fmt.comptimePrint("\"maxItems\":{d}", .{max_rules});
    };
};

// Those of `permissions`, which the program that writes the schema cannot import.
pub const modes = [_][]const u8{ "ask", "accept-edits", "auto", "full-access" };
pub const max_rules = 500;
pub const max_pattern_bytes = 1024;

pub const PermissionRule = struct {
    tool: enum { read, edit, shell, web, @"*" },
    /// Without it, the rule is for everything the tool does.
    pattern: ?[]const u8 = null,
    action: enum { allow, ask, deny },

    pub const schema_more = struct {
        pub const pattern = std.fmt.comptimePrint("\"maxLength\":{d}", .{max_pattern_bytes});
    };
};
