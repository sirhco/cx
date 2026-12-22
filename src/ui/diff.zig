//! The line diff of the cards. It lives in `shared.line_diff` (LA R1), where the tools count
//! lines with it too, so that a card's diff and its summary agree.
const line_diff = @import("../shared/shared.zig").line_diff;

pub const context_lines = line_diff.context_lines;
pub const Line = line_diff.Line;
pub const Budget = line_diff.Budget;
pub const Walk = line_diff.Walk;
pub const lines = line_diff.lines;
pub const compare = line_diff.compare;
