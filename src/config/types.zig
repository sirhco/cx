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

/// Compaction of long conversations (M2b R19). A project may set every key (R20).
pub const Compaction = struct {
    /// Compact before a request when the estimate reaches the limit.
    auto: bool = true,
    /// The share of the window, after the output reserve, that the limit is.
    threshold: f64 = 0.80,
    /// The limit's ceiling in tokens, whatever the window.
    max_tokens: u64 = 400_000,
    /// "provider/model" that writes summaries; empty: the provider's small model.
    model: []const u8 = "",

    pub const min_threshold = 0.30;
    pub const max_threshold = 0.95;
    pub const min_max_tokens = 20_000;

    pub const schema_more = struct {
        pub const threshold = "\"minimum\":0.3,\"maximum\":0.95";
        pub const max_tokens = "\"minimum\":20000";
    };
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
    compaction: Compaction = .{},
    /// One of `permissions.Mode.names`. Only from the user's layers.
    permission_mode: ?[]const u8 = null,
    /// For the schema only. Always empty after loading: the rules are in `Loaded`, where the
    /// user's and the project's are apart.
    permissions: []const PermissionRule = &.{},
    /// For the schema only (M2c R1). Always empty after loading: the hooks are in `Loaded`, where
    /// the user's and the project's are apart.
    hooks: Hooks = .{},
    /// For the schema only (M3a R1). Always empty after loading: the servers are in `Loaded`.
    mcp: std.json.ArrayHashMap(McpEntry) = .{},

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
    tool: enum { read, edit, shell, web, mcp, @"*" },
    /// Without it, the rule is for everything the tool does.
    pattern: ?[]const u8 = null,
    action: enum { allow, ask, deny },

    pub const schema_more = struct {
        pub const pattern = std.fmt.comptimePrint("\"maxLength\":{d}", .{max_pattern_bytes});
    };
};

/// Claude Code's `hooks` (M2c R1): for each event, groups with a matcher and their commands.
pub const Hooks = struct {
    SessionStart: []const HookGroup = &.{},
    UserPromptSubmit: []const HookGroup = &.{},
    PreToolUse: []const HookGroup = &.{},
    PostToolUse: []const HookGroup = &.{},
    PreCompact: []const HookGroup = &.{},
    Stop: []const HookGroup = &.{},
    Notification: []const HookGroup = &.{},
    /// Accepted; it fires from M3 on.
    SubagentStop: []const HookGroup = &.{},
};

pub const HookGroup = struct {
    /// A regular expression for the tool's name, for PreToolUse and PostToolUse. Absent, "" or "*": every tool.
    matcher: ?[]const u8 = null,
    hooks: []const HookCommand,
};

pub const HookCommand = struct {
    type: enum { command },
    command: []const u8,
    /// Seconds.
    timeout: u32 = 60,

    pub const schema_more = struct {
        pub const command = "\"maxLength\":4096";
        pub const timeout = "\"minimum\":1,\"maximum\":600";
    };
};

/// One MCP server (M3a R1): `local` takes `command`, `env` and `cwd`; `remote` takes `url`,
/// `headers` and `bearer_env`. `mcp_rules.zig` checks which keys go with which type.
pub const McpEntry = struct {
    type: enum { local, remote },
    command: ?[]const []const u8 = null,
    env: ?std.json.ArrayHashMap([]const u8) = null,
    cwd: ?[]const u8 = null,
    url: ?[]const u8 = null,
    headers: ?std.json.ArrayHashMap([]const u8) = null,
    bearer_env: ?[]const u8 = null,
    /// Milliseconds to wait for the server to start.
    timeout_ms: u32 = 10_000,
    enabled: bool = true,

    pub const schema_more = struct {
        pub const command = "\"minItems\":1,\"maxItems\":256";
        pub const env = "\"maxProperties\":64";
        pub const cwd = "\"maxLength\":4096";
        pub const url = "\"maxLength\":2048";
        pub const headers = "\"maxProperties\":32";
        pub const bearer_env = "\"pattern\":\"^[A-Za-z_][A-Za-z0-9_]*$\",\"maxLength\":256";
        pub const timeout_ms = "\"minimum\":1,\"maximum\":60000";
    };
};
