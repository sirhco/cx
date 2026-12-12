//! Recorded provider streams, embedded for unit tests.
pub const anthropic_tool_call = @embedFile("anthropic/tool_call.sse");
pub const openai_chat_tool_call = @embedFile("openai_chat/tool_call.sse");
pub const gemini_tool_call = @embedFile("gemini/tool_call.sse");
pub const gemini_no_blank_lines = @embedFile("gemini/no_blank_lines.sse");
pub const openai_responses_text = @embedFile("openai_responses/text.sse");
pub const openai_responses_tool_call = @embedFile("openai_responses/tool_call.sse");
