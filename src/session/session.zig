//! Session store front door: JSONL logs, blobs, meta, index, single-writer lock.
const std = @import("std");
pub const store = @import("store.zig");
pub const record = @import("record.zig");
pub const replay = @import("replay.zig");
pub const compact_apply = @import("compact_apply.zig");
pub const Store = store.Store;
pub const Session = store.Session;
pub const Meta = store.Meta;
pub const Summary = store.Summary;
pub const validBlobHandle = store.validBlobHandle;
pub const outputHandle = store.outputHandle;
pub const Record = record.Record;
pub const max_log_bytes = store.max_log_bytes;

test {
    std.testing.refAllDecls(@This());
    _ = @import("store.zig");
    _ = @import("record.zig");
    _ = @import("replay.zig");
    _ = @import("compact_apply.zig");
}
