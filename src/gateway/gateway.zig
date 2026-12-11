const std = @import("std");
pub const event = @import("event.zig");
pub const sse = @import("sse.zig");
pub const recovery = @import("recovery.zig");
pub const models = @import("models.zig");
pub const providers = @import("providers.zig");
pub const protocols = struct {
    pub const anthropic = @import("protocols/anthropic.zig");
    pub const openai_chat = @import("protocols/openai_chat.zig");
    pub const gemini = @import("protocols/gemini.zig");
    pub const rawjson = @import("protocols/rawjson.zig");
};
pub const Event = event.Event;
pub const Sink = event.Sink;
pub const Request = event.Request;
pub const Accumulator = event.Accumulator;
test {
    std.testing.refAllDecls(@This());
    _ = @import("event.zig");
    _ = @import("sse.zig");
    _ = @import("recovery.zig");
    _ = @import("models.zig");
    _ = @import("providers.zig");
    _ = @import("protocols/anthropic.zig");
    _ = @import("protocols/openai_chat.zig");
    _ = @import("protocols/gemini.zig");
    _ = @import("protocols/rawjson.zig");
}
