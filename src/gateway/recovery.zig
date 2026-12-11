//! Pure retry planner. Modeled on fx src/core/recovery/recovery.zig `step(state, event, now_ms) Plan`
//! (schedule, jitter, budget), trimmed to cx's needs. No I/O, clock, or allocation.
const std = @import("std");

pub const schedule_ms = [_]u64{ 1000, 2000, 4000, 8000, 16000, 30000 };
pub const Kind = enum { rate_limited, server_error, transport, empty_stream, deadline, context_overflow, auth_expired, client_error, cancelled };
pub const Failure = struct { kind: Kind, retry_after_ms: ?u64 = null };
pub const Event = union(enum) { failure: Failure, success };
pub const Plan = union(enum) { retry_after_ms: u64, refresh_auth_then_retry, compact_then_retry, fail, done };
pub const State = struct {
    budget_ms: u64 = 300_000,
    first_failure_ms: ?u64 = null,
    attempts: u32 = 0,
    refreshed_auth: bool = false,
    jitter_seed: ?u64 = null,
};

/// Decide what to do after `ev`. Pure: no I/O, clock, or allocation. All arithmetic on
/// caller times and server `retry_after_ms` saturates or wraps, so it cannot panic.
pub fn step(state: *State, ev: Event, now_ms: u64) Plan {
    switch (ev) {
        .success => {
            state.first_failure_ms = null;
            state.attempts = 0;
            state.refreshed_auth = false;
            return .done;
        },
        .failure => |f| switch (f.kind) {
            .cancelled, .client_error => return .fail,
            .context_overflow => return .compact_then_retry,
            .auth_expired => {
                if (state.refreshed_auth) return .fail;
                state.refreshed_auth = true;
                return .refresh_auth_then_retry;
            },
            .rate_limited, .server_error, .transport, .empty_stream, .deadline => {
                const first = state.first_failure_ms orelse blk: {
                    state.first_failure_ms = now_ms;
                    break :blk now_ms;
                };
                const elapsed = now_ms -| first;
                if (elapsed >= state.budget_ms) return .fail;
                const remaining = state.budget_ms - elapsed; // > 0 after the check above
                var delay = schedule_ms[@min(state.attempts, schedule_ms.len - 1)];
                if (state.jitter_seed) |seed| {
                    var prng = std.Random.DefaultPrng.init(seed +% state.attempts);
                    const pct = prng.random().intRangeAtMost(u64, 80, 120);
                    delay = delay * pct / 100; // delay <= 30_000, no overflow
                }
                if (f.retry_after_ms) |ra| {
                    // Untrusted server hint: a wait past the budget would only end in failure.
                    if (ra > remaining) return .fail;
                    delay = @max(delay, ra);
                }
                delay = @min(delay, remaining);
                state.attempts +|= 1;
                return .{ .retry_after_ms = delay };
            },
        },
    }
}

/// Map an HTTP error status (and body, for 400/413) to a failure kind.
pub fn classifyStatus(status: u16, body: []const u8) Kind {
    if (status == 429) return .rate_limited;
    if (status == 401) return .auth_expired;
    if (status >= 500) return .server_error;
    if (status == 400 or status == 413) {
        const needles = [_][]const u8{ "too long", "context window", "context length", "maximum context", "exceeds the context" };
        for (needles) |n| if (std.ascii.findIgnoreCase(body, n) != null) return .context_overflow;
    }
    return .client_error;
}

test "schedule is 1,2,4,8,16 then 30 s forever until the budget" {
    var st: State = .{};
    const want = [_]u64{ 1000, 2000, 4000, 8000, 16000, 30000, 30000, 30000 };
    var now: u64 = 10_000;
    for (want) |w| {
        const p = step(&st, .{ .failure = .{ .kind = .server_error } }, now);
        try std.testing.expectEqual(Plan{ .retry_after_ms = w }, p);
        now += w;
    }
}

test "budget exhaustion fails at exactly budget_ms after the first failure" {
    var st: State = .{ .budget_ms = 300_000 };
    _ = step(&st, .{ .failure = .{ .kind = .transport } }, 1_000);
    try std.testing.expect(step(&st, .{ .failure = .{ .kind = .transport } }, 300_999) != .fail);
    try std.testing.expectEqual(Plan.fail, step(&st, .{ .failure = .{ .kind = .transport } }, 301_000));
}

test "Retry-After wins when longer" {
    var st: State = .{};
    try std.testing.expectEqual(Plan{ .retry_after_ms = 7000 }, step(&st, .{ .failure = .{ .kind = .rate_limited, .retry_after_ms = 7000 } }, 0));
    try std.testing.expectEqual(Plan{ .retry_after_ms = 2000 }, step(&st, .{ .failure = .{ .kind = .rate_limited, .retry_after_ms = 500 } }, 7000));
}

test "auth refresh once, then fail; overflow asks for compaction; client errors fail" {
    var st: State = .{};
    try std.testing.expectEqual(Plan.refresh_auth_then_retry, step(&st, .{ .failure = .{ .kind = .auth_expired } }, 0));
    try std.testing.expectEqual(Plan.fail, step(&st, .{ .failure = .{ .kind = .auth_expired } }, 1));
    var st2: State = .{};
    try std.testing.expectEqual(Plan.compact_then_retry, step(&st2, .{ .failure = .{ .kind = .context_overflow } }, 0));
    try std.testing.expectEqual(Plan.fail, step(&st2, .{ .failure = .{ .kind = .client_error } }, 0));
    try std.testing.expectEqual(Plan.fail, step(&st2, .{ .failure = .{ .kind = .cancelled } }, 0));
}

test "success resets the state" {
    var st: State = .{};
    _ = step(&st, .{ .failure = .{ .kind = .server_error } }, 0);
    try std.testing.expectEqual(Plan.done, step(&st, .success, 5));
    try std.testing.expectEqual(Plan{ .retry_after_ms = 1000 }, step(&st, .{ .failure = .{ .kind = .server_error } }, 10));
}

test "jitter stays within ±20% and is deterministic per seed" {
    var a: State = .{ .jitter_seed = 42 };
    var b: State = .{ .jitter_seed = 42 };
    const pa = step(&a, .{ .failure = .{ .kind = .server_error } }, 0).retry_after_ms;
    const pb = step(&b, .{ .failure = .{ .kind = .server_error } }, 0).retry_after_ms;
    try std.testing.expectEqual(pa, pb);
    try std.testing.expect(pa >= 800 and pa <= 1200);
}

test "classifyStatus" {
    try std.testing.expectEqual(Kind.rate_limited, classifyStatus(429, ""));
    try std.testing.expectEqual(Kind.server_error, classifyStatus(503, ""));
    try std.testing.expectEqual(Kind.server_error, classifyStatus(529, ""));
    try std.testing.expectEqual(Kind.auth_expired, classifyStatus(401, ""));
    try std.testing.expectEqual(Kind.context_overflow, classifyStatus(400, "prompt is too long: 210000 tokens > 200000 maximum"));
    try std.testing.expectEqual(Kind.context_overflow, classifyStatus(400, "exceeds the context window"));
    try std.testing.expectEqual(Kind.client_error, classifyStatus(400, "bad field"));
}

test "clock skew and extreme values never panic" {
    // now_ms earlier than the first failure: elapsed saturates to 0, still retries.
    var st: State = .{};
    try std.testing.expectEqual(Plan{ .retry_after_ms = 1000 }, step(&st, .{ .failure = .{ .kind = .transport } }, 50_000));
    try std.testing.expectEqual(Plan{ .retry_after_ms = 2000 }, step(&st, .{ .failure = .{ .kind = .transport } }, 10));
    // Huge server Retry-After exceeds the remaining budget: fail fast.
    var st2: State = .{};
    const max = std.math.maxInt(u64);
    try std.testing.expectEqual(Plan.fail, step(&st2, .{ .failure = .{ .kind = .rate_limited, .retry_after_ms = max } }, max));
    // Saturated attempt counter and seed wrap.
    var st3: State = .{ .attempts = std.math.maxInt(u32), .jitter_seed = max, .budget_ms = max };
    const p = step(&st3, .{ .failure = .{ .kind = .server_error } }, 0).retry_after_ms;
    try std.testing.expect(p >= 24_000 and p <= 36_000);
    try std.testing.expectEqual(std.math.maxInt(u32), st3.attempts);
}

test "Retry-After within the remaining budget is honored" {
    var st: State = .{ .budget_ms = 300_000 };
    _ = step(&st, .{ .failure = .{ .kind = .server_error } }, 0);
    // elapsed 200 s, remaining 100 s; 90 s Retry-After fits.
    try std.testing.expectEqual(Plan{ .retry_after_ms = 90_000 }, step(&st, .{ .failure = .{ .kind = .rate_limited, .retry_after_ms = 90_000 } }, 200_000));
    // Exactly the remaining time is still honored.
    var st2: State = .{ .budget_ms = 300_000 };
    try std.testing.expectEqual(Plan{ .retry_after_ms = 300_000 }, step(&st2, .{ .failure = .{ .kind = .rate_limited, .retry_after_ms = 300_000 } }, 0));
}

test "Retry-After past the remaining budget fails fast" {
    var st: State = .{ .budget_ms = 300_000 };
    _ = step(&st, .{ .failure = .{ .kind = .server_error } }, 0);
    // elapsed 200 s, remaining 100 s; 100.001 s Retry-After cannot fit.
    try std.testing.expectEqual(Plan.fail, step(&st, .{ .failure = .{ .kind = .rate_limited, .retry_after_ms = 100_001 } }, 200_000));
    var st2: State = .{};
    try std.testing.expectEqual(Plan.fail, step(&st2, .{ .failure = .{ .kind = .rate_limited, .retry_after_ms = 86_400_000 } }, 0));
}

test "scheduled delay near the end of the budget is clamped to the remaining time" {
    var st: State = .{ .budget_ms = 300_000, .attempts = 10 };
    _ = step(&st, .{ .failure = .{ .kind = .server_error } }, 0);
    // Failure at 299 s would get 30 s from the schedule; only 1 s remains.
    try std.testing.expectEqual(Plan{ .retry_after_ms = 1_000 }, step(&st, .{ .failure = .{ .kind = .server_error } }, 299_000));
    // Jittered delay is clamped too.
    var j: State = .{ .budget_ms = 300_000, .attempts = 10, .jitter_seed = 7 };
    _ = step(&j, .{ .failure = .{ .kind = .transport } }, 0);
    try std.testing.expectEqual(Plan{ .retry_after_ms = 500 }, step(&j, .{ .failure = .{ .kind = .transport } }, 299_500));
}
