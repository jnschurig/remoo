const std = @import("std");

pub const default_buffer_ms = 64;
pub const default_period_ms = 10;

pub fn target(rate: u32, buffer_ms: u32) usize {
    return (@as(usize, rate) * buffer_ms + 999) / 1000;
}

const testing = std.testing;

test "target is the buffer in frames" {
    try testing.expectEqual(3072, target(48000, 64));
    try testing.expectEqual(2823, target(44100, 64));
    try testing.expectEqual(48, target(48000, 1));
}
