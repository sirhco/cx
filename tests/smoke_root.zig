//! Root of the `smoke` test module. It sits in `tests/` so the module can reach both
//! `smoke/smoke.zig` and the shared `e2e/harness.zig`.
test {
    _ = @import("smoke/smoke.zig");
}
