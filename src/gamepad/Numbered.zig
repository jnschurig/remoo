const std = @import("std");
const Analog = @import("Analog.zig");
const input = @import("input.zig");
const sdl = @import("sdl.zig");

const Numbered = @This();

const shortest_travel = std.math.maxInt(i16) / 2;

axes: [input.max_axes]?input.AxisEnd = @splat(null),

pub fn update(n: *Numbered, state: sdl.Joystick.State, threshold_pct: u8) input.Set {
    var set: input.Set = .empty;
    for (0..input.max_buttons) |i| {
        if (state.buttons >> @intCast(i) & 1 != 0) set.insert(input.numberedButton(i));
    }
    for (&n.axes, state.axes, state.rest, 0..) |*held, value, rest, i| {
        held.* = pushed(value, rest, threshold_pct, held.*);
        if (held.*) |end| set.insert(input.numberedAxis(i, end));
    }
    for (state.hats, 0..) |hat, i| for (std.enums.values(input.HatDirection)) |d| {
        if (hat >> @backingInt(d) & 1 != 0) set.insert(input.numberedHat(i, d));
    };
    return set;
}

fn pushed(value: i16, rest: i16, threshold_pct: u8, held: ?input.AxisEnd) ?input.AxisEnd {
    const end: input.AxisEnd = if (value < rest) .negative else .positive;
    const last: i32 = if (end == .negative) std.math.minInt(i16) else std.math.maxInt(i16);
    const travel = @abs(last - rest);
    if (travel < shortest_travel) return null;
    const moved = @abs(@as(i32, value) - rest);
    return if (Analog.past(@floatFromInt(moved), @floatFromInt(travel), threshold_pct, held == end)) end else null;
}

const testing = std.testing;

fn expectAxis(n: *Numbered, value: i16, rest: i16, want: []const input.Input) !void {
    var state: sdl.Joystick.State = .{};
    state.axes[1] = value;
    state.rest[1] = rest;
    try testing.expectEqual(input.Set.initMany(want), n.update(state, 50));
}

test "buttons and hats, a hat's corner as two directions" {
    var n: Numbered = .{};
    var state: sdl.Joystick.State = .{ .buttons = 1 << 2 | 1 << 31 };
    try testing.expectEqual(input.Set.initMany(&.{ .j03, .j32 }), n.update(state, 50));
    state = .{};
    state.hats[1] = 1 | 2;
    try testing.expectEqual(input.Set.initMany(&.{ .hat2_up, .hat2_right }), n.update(state, 50));
    state.hats[1] = 4 | 8;
    try testing.expectEqual(input.Set.initMany(&.{ .hat2_down, .hat2_left }), n.update(state, 50));
}

test "an axis presses at the threshold, each way, and releases a little below it" {
    var n: Numbered = .{};
    try expectAxis(&n, 16000, 0, &.{});
    try expectAxis(&n, 16500, 0, &.{.@"axis2+"});
    try expectAxis(&n, 15000, 0, &.{.@"axis2+"});
    try expectAxis(&n, 14000, 0, &.{});
    try expectAxis(&n, 15000, 0, &.{});
    try expectAxis(&n, -32768, 0, &.{.@"axis2-"});
    try expectAxis(&n, 32767, 0, &.{.@"axis2+"});
}

test "an axis that rests at one end, as a trigger does, only presses toward the other" {
    var n: Numbered = .{};
    try expectAxis(&n, -32768, -32768, &.{});
    try expectAxis(&n, -1000, -32768, &.{});
    try expectAxis(&n, 1000, -32768, &.{.@"axis2+"});
    try expectAxis(&n, -32768, -32768, &.{});
    try expectAxis(&n, -32768, -32000, &.{});
    try expectAxis(&n, 32767, 32767, &.{});
    try expectAxis(&n, -32768, 32767, &.{.@"axis2-"});
}
