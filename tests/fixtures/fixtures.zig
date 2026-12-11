//! Recorded provider streams, embedded for unit tests.
pub const anthropic_tool_call = @embedFile("anthropic/tool_call.sse");
pub const openai_chat_tool_call = @embedFile("openai_chat/tool_call.sse");
