//! Root of the `zig build fuzz` binary. Import every file that holds a
//! `test "fuzz: <name>"` listed in tests/fuzz/targets.json.
test {
    _ = @import("fuzz_seed");
    _ = @import("acp/wire.zig");
    _ = @import("auth/store.zig");
    _ = @import("auth/oauth.zig");
    _ = @import("auth/google_cloud.zig");
    _ = @import("auth/jwt.zig");
    _ = @import("auth/github_device.zig");
    _ = @import("config/jsonc.zig");
    _ = @import("config/permission_rules.zig");
    _ = @import("config/hook_rules.zig");
    _ = @import("config/mcp_rules.zig");
    _ = @import("config/lsp_rules.zig");
    _ = @import("lsp/fuzz.zig");
    _ = @import("mcp/jsonrpc.zig");
    _ = @import("mcp/content.zig");
    _ = @import("mcp/sse.zig");
    _ = @import("permissions/permissions_fuzz.zig");
    _ = @import("permissions/store.zig");
    _ = @import("hooks/trust.zig");
    _ = @import("gateway/sse.zig");
    _ = @import("hooks/verdict.zig");
    _ = @import("gateway/recovery.zig");
    _ = @import("gateway/fake.zig");
    _ = @import("gateway/copilot_models.zig");
    _ = @import("gateway/protocols/anthropic.zig");
    _ = @import("gateway/protocols/openai_chat.zig");
    _ = @import("gateway/protocols/openai_responses.zig");
    _ = @import("gateway/protocols/gemini.zig");
    _ = @import("session/replay.zig");
    _ = @import("tools/registry.zig");
    _ = @import("tools/edit_apply.zig");
    _ = @import("tools/patch.zig");
    _ = @import("tools/search/search_fuzz.zig");
    _ = @import("tools/html_md.zig");
    _ = @import("tools/web_tools.zig");
    _ = @import("shared/sanitize.zig");
    _ = @import("shared/paths.zig");
    _ = @import("skills/frontmatter.zig");
    _ = @import("subagent/frontmatter.zig");
    _ = @import("subagent/task_tool.zig");
    _ = @import("vcs/porcelain.zig");
    _ = @import("workflow/fuzz.zig");
    _ = @import("ui/keys.zig");
    _ = @import("ui/markdown.zig");
}
