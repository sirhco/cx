//! M3b R22, R25: at most `max_children` children of a turn at once, started strictly in call
//! order. A ticket counter under a mutex: a plain semaphore would not keep the order.
const std = @import("std");
const defs = @import("defs.zig");

pub const TaskSlots = struct {
    mutex: std.Io.Mutex = .init,
    cond: std.Io.Condition = .init,
    // Under `mutex`:
    next_ticket: u32 = 0,
    /// The ticket whose turn it is to get a slot.
    serving: u32 = 0,
    running: u32 = 0,
    /// Tickets that left without a slot (a cancel): `serving` moves past them.
    gone: std.bit_set.Integer(defs.max_tasks_per_turn) = .empty,
    max: u32 = defs.max_children,
    /// The tickets in the order they got a slot (tests read it).
    order: [defs.max_tasks_per_turn]u32 = undefined,
    order_len: usize = 0,

    /// On the parent turn's task, in call order. At most `max_tasks_per_turn` per turn.
    pub fn take(s: *TaskSlots, io: std.Io) u32 {
        s.mutex.lockUncancelable(io);
        defer s.mutex.unlock(io);
        std.debug.assert(s.next_ticket < defs.max_tasks_per_turn);
        defer s.next_ticket += 1;
        return s.next_ticket;
    }

    /// Waits until it is `ticket`'s turn and a slot is free. False: `cancel` was set first.
    /// `error.Canceled`: the task was cancelled. Either way the ticket is gone, and later ones go on.
    pub fn acquire(s: *TaskSlots, io: std.Io, ticket: u32, cancel: *const std.atomic.Value(bool)) error{Canceled}!bool {
        s.mutex.lockUncancelable(io);
        defer s.mutex.unlock(io);
        while (s.serving != ticket or s.running >= s.max) {
            if (cancel.load(.acquire)) {
                s.leave(io, ticket);
                return false;
            }
            s.cond.wait(io, &s.mutex) catch |e| {
                s.leave(io, ticket);
                return e;
            };
        }
        if (cancel.load(.acquire)) {
            s.leave(io, ticket);
            return false;
        }
        s.running += 1;
        s.serving += 1;
        s.skipGone();
        s.order[s.order_len] = ticket;
        s.order_len += 1;
        s.cond.broadcast(io);
        return true;
    }

    pub fn release(s: *TaskSlots, io: std.Io) void {
        s.mutex.lockUncancelable(io);
        defer s.mutex.unlock(io);
        s.running -= 1;
        s.cond.broadcast(io);
    }

    /// Wakes every waiter, so that it looks at the cancel flag.
    pub fn wake(s: *TaskSlots, io: std.Io) void {
        s.mutex.lockUncancelable(io);
        defer s.mutex.unlock(io);
        s.cond.broadcast(io);
    }

    /// The ticket of a call that will never ask for its slot (`run` never happened): the tickets
    /// after it go on. Nothing for a ticket that has had its slot or has left.
    pub fn forget(s: *TaskSlots, io: std.Io, ticket: u32) void {
        s.mutex.lockUncancelable(io);
        defer s.mutex.unlock(io);
        if (ticket < s.serving or s.gone.isSet(ticket)) return;
        s.leave(io, ticket);
    }

    fn leave(s: *TaskSlots, io: std.Io, ticket: u32) void {
        s.gone.set(ticket);
        s.skipGone();
        s.cond.broadcast(io);
    }

    fn skipGone(s: *TaskSlots) void {
        while (s.serving < s.next_ticket and s.gone.isSet(s.serving)) s.serving += 1;
    }
};

const T = std.testing;

/// Holds a slot until `hold` is set.
fn holder(s: *TaskSlots, io: std.Io, ticket: u32, cancel: *const std.atomic.Value(bool), hold: *std.Io.Event, started: *bool) void {
    started.* = s.acquire(io, ticket, cancel) catch false;
    if (!started.*) return;
    hold.wait(io) catch {};
    s.release(io);
}

/// Waits until `n` tickets have had a slot (10 s at most: only against a hang).
fn waitOrder(s: *TaskSlots, io: std.Io, n: usize) void {
    s.mutex.lockUncancelable(io);
    defer s.mutex.unlock(io);
    while (s.order_len < n) s.cond.waitTimeout(io, &s.mutex, .{ .duration = .{ .raw = .fromSeconds(10), .clock = .awake } }) catch return;
}

test "M3b R22, R35: six tickets get slots in call order, at most 4 at once" {
    const io = T.io;
    var s: TaskSlots = .{};
    var cancel = std.atomic.Value(bool).init(false);
    var tickets: [6]u32 = undefined;
    for (&tickets) |*t| t.* = s.take(io);
    var holds: [6]std.Io.Event = @splat(.unset);
    var started: [6]bool = @splat(false);
    var group: std.Io.Group = .init;
    defer group.cancel(io);
    // Asked in reverse order: the order comes from the tickets, not from who asks first.
    var i: usize = 6;
    while (i > 0) {
        i -= 1;
        try group.concurrent(io, holder, .{ &s, io, tickets[i], &cancel, &holds[i], &started[i] });
    }
    waitOrder(&s, io, 4);
    {
        s.mutex.lockUncancelable(io);
        defer s.mutex.unlock(io);
        try T.expectEqualSlices(u32, &.{ 0, 1, 2, 3 }, s.order[0..s.order_len]);
        try T.expectEqual(@as(u32, 4), s.running);
    }
    holds[2].set(io);
    waitOrder(&s, io, 5);
    {
        s.mutex.lockUncancelable(io);
        defer s.mutex.unlock(io);
        try T.expectEqualSlices(u32, &.{ 0, 1, 2, 3, 4 }, s.order[0..s.order_len]);
    }
    for (&holds) |*h| h.set(io);
    try group.await(io);
    try T.expectEqualSlices(u32, &.{ 0, 1, 2, 3, 4, 5 }, s.order[0..s.order_len]);
    for (started) |b| try T.expect(b);
    try T.expectEqual(@as(u32, 0), s.running);
}

test "M3b R22: a ticket that never asks is forgotten, and the next one gets its slot" {
    const io = T.io;
    var s: TaskSlots = .{ .max = 1 };
    var cancel = std.atomic.Value(bool).init(false);
    const never = s.take(io);
    const next = s.take(io);
    s.forget(io, never);
    // Without `forget`, this would wait for `never` forever.
    try T.expect(try s.acquire(io, next, &cancel));
    // Forgetting a ticket that has its slot changes nothing.
    s.forget(io, next);
    try T.expectEqual(@as(u32, 1), s.running);
    s.release(io);
    try T.expectEqualSlices(u32, &.{1}, s.order[0..s.order_len]);
}

test "M3b R25: after a cancel, waiting tickets leave and none starts" {
    const io = T.io;
    var s: TaskSlots = .{ .max = 1 };
    var cancel = std.atomic.Value(bool).init(false);
    const first = s.take(io);
    const t1 = s.take(io);
    const t2 = s.take(io);
    try T.expect(try s.acquire(io, first, &cancel));
    var holds: [2]std.Io.Event = @splat(.unset);
    var started: [2]bool = @splat(true);
    var group: std.Io.Group = .init;
    defer group.cancel(io);
    try group.concurrent(io, holder, .{ &s, io, t1, &cancel, &holds[0], &started[0] });
    try group.concurrent(io, holder, .{ &s, io, t2, &cancel, &holds[1], &started[1] });
    cancel.store(true, .release);
    s.wake(io);
    try group.await(io);
    try T.expect(!started[0] and !started[1]);
    s.release(io);
    try T.expectEqualSlices(u32, &.{0}, s.order[0..s.order_len]);
}

test "M3b R25: a cancelled waiter's ticket is skipped, and the next one goes on" {
    const io = T.io;
    var s: TaskSlots = .{ .max = 1 };
    var cancel = std.atomic.Value(bool).init(false);
    const first = s.take(io);
    const t1 = s.take(io);
    const t2 = s.take(io);
    try T.expect(try s.acquire(io, first, &cancel));
    const Ask = struct {
        fn one(sl: *TaskSlots, i: std.Io, t: u32, c: *const std.atomic.Value(bool)) error{Canceled}!bool {
            const got = try sl.acquire(i, t, c);
            if (got) sl.release(i);
            return got;
        }
    };
    var f1 = try io.concurrent(Ask.one, .{ &s, io, t1, &cancel });
    var f2 = try io.concurrent(Ask.one, .{ &s, io, t2, &cancel });
    try T.expectError(error.Canceled, f1.cancel(io));
    s.release(io);
    try T.expect(try f2.await(io));
    try T.expectEqualSlices(u32, &.{ 0, 2 }, s.order[0..s.order_len]);
}
