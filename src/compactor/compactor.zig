//! Compaction: what is summarised and kept, the summary request, and the model that writes it
//! (spec docs/orchestration/specs/2026-12-14-cx-m2b-compaction-design.md). Depends on `shared`,
//! `config`, `gateway` and `session` only.
pub const model = @import("model.zig");

test {
    _ = @import("model.zig");
}
