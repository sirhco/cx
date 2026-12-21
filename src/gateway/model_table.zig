//! ML (Live): cx's built-in model table, in a file that imports nothing, so the smoke test can
//! make it a module of its own (`cx_models` in `build.zig`). `models.zig` re-exports it.

pub const Model = struct { provider: []const u8, id: []const u8, context_window: u32, max_output: u32, reasoning: bool = false };

/// Built-in table; updated only by releases (spec Global Constraints). Unknown models get
/// the defaults in `lookup`. Limits come from models.dev; `context_window` is its input
/// limit where it lists one. For `openai` and `copilot`, `reasoning` selects the Responses
/// API (`providers.resolve`), so `copilot` models that Copilot serves only through Chat
/// Completions leave it unset. `max_output` is also the output size cx asks for.
pub const table = [_]Model{
    .{ .provider = "anthropic", .id = "claude-opus-5-5", .context_window = 1_000_000, .max_output = 32_000, .reasoning = true },
    .{ .provider = "anthropic", .id = "claude-sonnet-5-5", .context_window = 1_000_000, .max_output = 64_000, .reasoning = true },
    .{ .provider = "anthropic", .id = "claude-haiku-5-5", .context_window = 1_000_000, .max_output = 32_000 },
    .{ .provider = "google-cloud", .id = "gemini-3.8-flash", .context_window = 1_048_576, .max_output = 65_536, .reasoning = true },
    .{ .provider = "google-cloud", .id = "gemini-2.5-pro", .context_window = 1_048_576, .max_output = 65_536, .reasoning = true },
    .{ .provider = "google-cloud", .id = "gemini-2.5-flash", .context_window = 1_048_576, .max_output = 65_536, .reasoning = true },
    .{ .provider = "google", .id = "gemini-3.8-flash", .context_window = 1_048_576, .max_output = 65_536, .reasoning = true },
    .{ .provider = "google", .id = "gemini-3.5-flash", .context_window = 1_048_576, .max_output = 65_536, .reasoning = true },
    .{ .provider = "google", .id = "gemini-3.1-pro-preview", .context_window = 1_048_576, .max_output = 65_536, .reasoning = true },
    .{ .provider = "google", .id = "gemini-2.5-pro", .context_window = 1_048_576, .max_output = 65_536, .reasoning = true },
    .{ .provider = "google", .id = "gemini-2.5-flash", .context_window = 1_048_576, .max_output = 65_536, .reasoning = true },
    .{ .provider = "openai", .id = "gpt-5.5", .context_window = 922_000, .max_output = 128_000, .reasoning = true },
    .{ .provider = "openai", .id = "gpt-5.4", .context_window = 922_000, .max_output = 128_000, .reasoning = true },
    .{ .provider = "openai", .id = "gpt-5.4-mini", .context_window = 272_000, .max_output = 128_000, .reasoning = true },
    .{ .provider = "openai", .id = "gpt-5.3-codex", .context_window = 272_000, .max_output = 128_000, .reasoning = true },
    .{ .provider = "openai", .id = "gpt-5.2", .context_window = 272_000, .max_output = 128_000, .reasoning = true },
    .{ .provider = "openai", .id = "gpt-5.1", .context_window = 272_000, .max_output = 128_000, .reasoning = true },
    .{ .provider = "openai", .id = "gpt-5", .context_window = 272_000, .max_output = 128_000, .reasoning = true },
    .{ .provider = "openai", .id = "gpt-5.5-pro", .context_window = 922_000, .max_output = 128_000, .reasoning = true },
    .{ .provider = "openai", .id = "gpt-5.4-pro", .context_window = 922_000, .max_output = 128_000, .reasoning = true },
    .{ .provider = "openai", .id = "gpt-5.4-nano", .context_window = 272_000, .max_output = 128_000, .reasoning = true },
    .{ .provider = "openai", .id = "gpt-5.3-codex-spark", .context_window = 100_000, .max_output = 32_000, .reasoning = true },
    .{ .provider = "openai", .id = "gpt-5.2-codex", .context_window = 272_000, .max_output = 128_000, .reasoning = true },
    .{ .provider = "openai", .id = "gpt-5.2-pro", .context_window = 272_000, .max_output = 128_000, .reasoning = true },
    .{ .provider = "openai", .id = "gpt-5.1-codex", .context_window = 272_000, .max_output = 128_000, .reasoning = true },
    .{ .provider = "openai", .id = "gpt-5.1-codex-max", .context_window = 272_000, .max_output = 128_000, .reasoning = true },
    .{ .provider = "openai", .id = "gpt-5.1-codex-mini", .context_window = 272_000, .max_output = 128_000, .reasoning = true },
    .{ .provider = "openai", .id = "gpt-5-codex", .context_window = 272_000, .max_output = 128_000, .reasoning = true },
    .{ .provider = "openai", .id = "gpt-5-mini", .context_window = 272_000, .max_output = 128_000, .reasoning = true },
    .{ .provider = "openai", .id = "gpt-5-nano", .context_window = 272_000, .max_output = 128_000, .reasoning = true },
    .{ .provider = "openai", .id = "gpt-5-pro", .context_window = 272_000, .max_output = 272_000, .reasoning = true },
    .{ .provider = "openai", .id = "o4-mini", .context_window = 200_000, .max_output = 100_000, .reasoning = true },
    .{ .provider = "openai", .id = "o3", .context_window = 200_000, .max_output = 100_000, .reasoning = true },
    .{ .provider = "openai", .id = "o3-pro", .context_window = 200_000, .max_output = 100_000, .reasoning = true },
    .{ .provider = "openai", .id = "o3-mini", .context_window = 200_000, .max_output = 100_000, .reasoning = true },
    .{ .provider = "openai", .id = "o1", .context_window = 200_000, .max_output = 100_000, .reasoning = true },
    .{ .provider = "openai", .id = "o1-pro", .context_window = 200_000, .max_output = 100_000, .reasoning = true },
    .{ .provider = "openai", .id = "gpt-4.1", .context_window = 1_047_576, .max_output = 32_768 },
    .{ .provider = "chatgpt", .id = "gpt-5.5", .context_window = 272_000, .max_output = 128_000, .reasoning = true },
    .{ .provider = "chatgpt", .id = "gpt-5.4", .context_window = 272_000, .max_output = 128_000, .reasoning = true },
    .{ .provider = "chatgpt", .id = "gpt-5.4-mini", .context_window = 272_000, .max_output = 128_000, .reasoning = true },
    .{ .provider = "copilot", .id = "claude-sonnet-5", .context_window = 1_000_000, .max_output = 128_000, .reasoning = true },
    .{ .provider = "copilot", .id = "claude-opus-4.8", .context_window = 168_000, .max_output = 64_000, .reasoning = true },
    .{ .provider = "copilot", .id = "claude-sonnet-4.6", .context_window = 168_000, .max_output = 32_000, .reasoning = true },
    .{ .provider = "copilot", .id = "claude-haiku-4.5", .context_window = 136_000, .max_output = 64_000, .reasoning = true },
    .{ .provider = "copilot", .id = "gpt-5.5", .context_window = 272_000, .max_output = 128_000, .reasoning = true },
    .{ .provider = "copilot", .id = "gpt-5.4", .context_window = 272_000, .max_output = 128_000, .reasoning = true },
    .{ .provider = "copilot", .id = "gpt-5.4-mini", .context_window = 272_000, .max_output = 128_000, .reasoning = true },
    .{ .provider = "copilot", .id = "gpt-5.3-codex", .context_window = 272_000, .max_output = 128_000, .reasoning = true },
    .{ .provider = "copilot", .id = "gpt-5-mini", .context_window = 128_000, .max_output = 64_000 },
    .{ .provider = "copilot", .id = "gpt-4.1", .context_window = 128_000, .max_output = 16_384 },
    .{ .provider = "copilot", .id = "gemini-3.1-pro-preview", .context_window = 136_000, .max_output = 64_000 },
};
