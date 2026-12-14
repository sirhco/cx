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
};

pub const PermissionRule = struct {
    tool: enum { read, edit, shell, web, @"*" },
    /// Without it, the rule is for everything the tool does.
    pattern: ?[]const u8 = null,
    action: enum { allow, ask, deny },
};
