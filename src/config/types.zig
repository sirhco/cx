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

/// M4b-1 R14: `cx workflow`'s check. Only from the user's layers.
pub const Workflow = struct {
    /// The check command; null: `--check`, or the one found in the project.
    check: ?[]const u8 = null,
    check_timeout_s: u32 = 1200,

    pub const min_timeout_s = 1;
    pub const max_timeout_s = 86_400;

    pub const schema_more = struct {
        pub const check = "\"minLength\":1";
        pub const check_timeout_s = "\"minimum\":1,\"maximum\":86400";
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
    /// For the schema only (M4a R1, R5). Never set after loading: the rules are in `Loaded.lsp`.
    lsp: LspSetting = .{},
    /// For the schema only (M3b R1, R3). Always empty after loading: the entries are in
    /// `Loaded.user_agents`; a project's are dropped.
    agent: std.json.ArrayHashMap(AgentEntry) = .{},
    /// The primary agent of a new session (M3b R9). Only from the user's layers.
    default_agent: ?[]const u8 = null,
    /// M4b-1 R14: only from the user's layers.
    workflow: Workflow = .{},

    /// What the types do not say, for the schema.
    pub const schema_more = struct {
        pub const permission_mode = "\"enum\":[\"" ++ modes[0] ++ "\",\"" ++ modes[1] ++ "\",\"" ++ modes[2] ++ "\",\"" ++ modes[3] ++ "\"]";
        pub const permissions = std.fmt.comptimePrint("\"maxItems\":{d}", .{max_rules});
        pub const agent = "\"maxProperties\":200,\"propertyNames\":{\"pattern\":\"^[a-z0-9][a-z0-9-]{0,31}$\"}";
    };
};

/// One agent of the user's config (M3b R1), for the schema only: `config/agent_rules.zig`
/// reads the entries, and every field there is optional.
pub const AgentEntry = struct {
    description: []const u8 = "",
    mode: enum { primary, subagent, all } = .subagent,
    /// `provider/model`, or `inherit`.
    model: []const u8 = "",
    prompt: []const u8 = "",
    tools: []const []const u8 = &.{},
    permissions: []const AgentRule = &.{},
    steps: u32 = 10_000,
    hidden: bool = false,
    /// Only for `title` (R12).
    disable: bool = false,

    pub const schema_more = struct {
        pub const description = "\"maxLength\":1024";
        pub const prompt = "\"maxLength\":65536";
        pub const tools = "\"maxItems\":256";
        pub const permissions = "\"maxItems\":500";
        pub const steps = "\"minimum\":1,\"maximum\":10000";
    };
};

/// An agent's rule: as a top-level one, but only `ask` and `deny` (M3b R1).
pub const AgentRule = struct {
    tool: enum { read, edit, shell, web, mcp, @"*" },
    pattern: ?[]const u8 = null,
    action: enum { ask, deny },

    pub const schema_more = struct {
        pub const pattern = std.fmt.comptimePrint("\"maxLength\":{d}", .{max_pattern_bytes});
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

/// `lsp` (M4a R1), for the schema only: `false`, `true`, or an object of `LspEntry`.
pub const LspSetting = struct {
    /// `schema.zig` writes `anyOf` boolean or an object of at most `schema_max_entries` of these.
    pub const schema_bool_or_map = LspEntry;
    pub const schema_max_entries = 32;
};

/// One language server (M4a R1), for the schema only: `config/lsp_rules.zig` reads the entries.
pub const LspEntry = struct {
    disabled: ?bool = null,
    command: ?[]const []const u8 = null,
    extensions: ?[]const []const u8 = null,

    pub const schema_more = struct {
        pub const command = "\"minItems\":1,\"maxItems\":64";
        pub const extensions = "\"minItems\":1,\"maxItems\":32";
    };
};
