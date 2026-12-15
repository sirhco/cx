//! Compaction: what is summarised and kept, the summary request, and the model that writes it
//! (spec docs/orchestration/specs/2026-12-14-cx-m2b-compaction-design.md). Depends on `shared`,
//! `config`, `gateway` and `session` only.
pub const model = @import("model.zig");
pub const budget = @import("budget.zig");
pub const plan = @import("plan.zig");
pub const prompt = @import("prompt.zig");
pub const run = @import("run.zig");

test {
    _ = @import("prompt.zig");
    _ = @import("run.zig");
    _ = @import("model.zig");
    _ = @import("budget.zig");
    _ = @import("plan.zig");
}
