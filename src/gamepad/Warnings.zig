const std = @import("std");
const text = @import("../term/text.zig");

const log = std.log.scoped(.gamepad);

const Warnings = @This();

pub const Text = text.Message(256);

const room = 16;

waiting: [room]Text = undefined,
len: usize = 0,

pub fn add(w: *Warnings, comptime fmt: []const u8, args: anytype) void {
    if (w.len == room) return log.warn("too many warnings at once; not shown: " ++ fmt, args);
    w.waiting[w.len] = .{};
    w.waiting[w.len].set(fmt, args);
    w.len += 1;
}

pub fn first(w: *const Warnings) ?*const Text {
    return if (w.len == 0) null else &w.waiting[0];
}

pub fn dropFirst(w: *Warnings) void {
    w.len -= 1;
    std.mem.copyForwards(Text, w.waiting[0..w.len], w.waiting[1 .. w.len + 1]);
}

const testing = std.testing;

test "warnings come out in order, and those past the room are left to the log" {
    const logs = @import("../testing/logs.zig");
    const lv = logs.quiet();
    defer logs.restore(lv);
    var w: Warnings = .{};
    for (0..room + 1) |i| w.add("{d}", .{i});
    for (0..room) |i| {
        try testing.expectFmt(w.first().?.message(), "{d}", .{i});
        w.dropFirst();
    }
    try testing.expectEqual(null, w.first());
}
