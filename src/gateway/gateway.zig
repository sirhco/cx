const std = @import("std");
pub const event = @import("event.zig");
pub const sse = @import("sse.zig");
pub const recovery = @import("recovery.zig");
pub const models = @import("models.zig");
pub const prices = @import("prices.zig");
pub const providers = @import("providers.zig");
pub const stream = @import("stream.zig");
pub const fake = @import("fake.zig");
pub const secrets = @import("secrets.zig");
/// ML R9: the reply of Copilot's `GET /models`.
pub const copilot_models = @import("copilot_models.zig");
pub const protocols = struct {
    pub const anthropic = @import("protocols/anthropic.zig");
    pub const openai_chat = @import("protocols/openai_chat.zig");
    pub const openai_responses = @import("protocols/openai_responses.zig");
    pub const gemini = @import("protocols/gemini.zig");
    pub const rawjson = @import("protocols/rawjson.zig");
};
pub const Event = event.Event;
pub const Sink = event.Sink;
pub const Request = event.Request;
pub const Accumulator = event.Accumulator;
pub const Gateway = stream.Gateway;
pub const Outcome = stream.Outcome;
test {
    std.testing.refAllDecls(@This());
    _ = @import("event.zig");
    _ = @import("sse.zig");
    _ = @import("recovery.zig");
    _ = @import("models.zig");
    _ = @import("prices.zig");
    _ = @import("providers.zig");
    _ = @import("stream.zig");
    _ = @import("stream_providers_test.zig");
    _ = @import("fake.zig");
    _ = @import("secrets.zig");
    _ = @import("copilot_models.zig");
    _ = @import("protocols/anthropic.zig");
    _ = @import("protocols/openai_chat.zig");
    _ = @import("protocols/openai_responses.zig");
    _ = @import("protocols/gemini.zig");
    _ = @import("protocols/rawjson.zig");
}
