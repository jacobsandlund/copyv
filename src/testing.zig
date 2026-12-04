const std = @import("std");

pub inline fn repeat(comptime bytes: []const u8, comptime count: usize) *const [bytes.len * count]u8 {
    comptime {
        const copies: [count][bytes.len]u8 = @splat(bytes[0..bytes.len].*);
        return std.mem.asBytes(&copies);
    }
}
