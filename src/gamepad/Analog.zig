const std = @import("std");
const sdl = @import("sdl.zig");
const input = @import("input.zig");

const Analog = @This();

const release_below_pct = 5;
const turn_past_deg = 5;
const full: f32 = std.math.maxInt(i16);

left: Stick = .{},
right: Stick = .{},
l2: Trigger = .{},
r2: Trigger = .{},

pub const Thresholds = struct {
    stick: u8 = 50,
    trigger: u8 = 25,
};

pub fn update(a: *Analog, state: sdl.State, thresholds: Thresholds) input.Set {
    var set: input.Set = .empty;
    if (a.left.update(state.axis(.left_x), state.axis(.left_y), thresholds.stick)) |d| {
        d.insertInto(&set, .{ .up = .lstick_up, .down = .lstick_down, .left = .lstick_left, .right = .lstick_right });
    }
    if (a.right.update(state.axis(.right_x), state.axis(.right_y), thresholds.stick)) |d| {
        d.insertInto(&set, .{ .up = .rstick_up, .down = .rstick_down, .left = .rstick_left, .right = .rstick_right });
    }
    if (a.l2.update(state.axis(.left_trigger), thresholds.trigger)) set.insert(.l2);
    if (a.r2.update(state.axis(.right_trigger), thresholds.trigger)) set.insert(.r2);
    return set;
}

pub fn past(amount: f32, most: f32, threshold_pct: u8, held: bool) bool {
    const pct = if (held) threshold_pct -| release_below_pct else threshold_pct;
    return amount * 100 >= @as(f32, @floatFromInt(pct)) * most;
}

const Trigger = struct {
    held: bool = false,

    fn update(t: *Trigger, value: i16, threshold_pct: u8) bool {
        t.held = past(@floatFromInt(value), full, threshold_pct, t.held);
        return t.held;
    }
};

const Stick = struct {
    direction: ?Direction = null,

    fn update(s: *Stick, x: i16, y: i16, threshold_pct: u8) ?Direction {
        const fx: f32 = @floatFromInt(x);
        const fy: f32 = @floatFromInt(y);
        if (!past(std.math.hypot(fx, fy), full, threshold_pct, s.direction != null)) {
            s.direction = null;
            return null;
        }
        const degrees = std.math.radiansToDegrees(std.math.atan2(-fy, fx));
        if (s.direction) |d| if (d.degreesFrom(degrees) <= Direction.half_width + turn_past_deg) return d;
        s.direction = .nearest(degrees);
        return s.direction;
    }
};

const Direction = enum(u3) {
    right,
    up_right,
    up,
    up_left,
    left,
    down_left,
    down,
    down_right,

    const width = 45.0;
    const half_width = width / 2.0;

    const Inputs = struct {
        up: input.Input,
        down: input.Input,
        left: input.Input,
        right: input.Input,
    };

    fn nearest(degrees: f32) Direction {
        const turns: i32 = @intFromFloat(@round(degrees / width));
        return @fromBackingInt(@as(u3, @intCast(@mod(turns, 8))));
    }

    fn degreesFrom(d: Direction, degrees: f32) f32 {
        const center = @as(f32, @floatFromInt(@backingInt(d))) * width;
        const apart = @mod(degrees - center, 360.0);
        return @min(apart, 360.0 - apart);
    }

    fn insertInto(d: Direction, set: *input.Set, inputs: Inputs) void {
        switch (d) {
            .up_right, .up, .up_left => set.insert(inputs.up),
            .down_left, .down, .down_right => set.insert(inputs.down),
            .left, .right => {},
        }
        switch (d) {
            .up_left, .left, .down_left => set.insert(inputs.left),
            .up_right, .right, .down_right => set.insert(inputs.right),
            .up, .down => {},
        }
    }
};

const testing = std.testing;

const Side = enum { left, right };

fn pushed(side: Side, degrees: f32, pct: f32) sdl.State {
    const radians = std.math.degreesToRadians(degrees);
    const x: i16 = @intFromFloat(@round(@cos(radians) * pct / 100 * full));
    const y: i16 = @intFromFloat(@round(-@sin(radians) * pct / 100 * full));
    var state: sdl.State = .{};
    state.axes[@backingInt(@as(sdl.Axis, if (side == .left) .left_x else .right_x))] = x;
    state.axes[@backingInt(@as(sdl.Axis, if (side == .left) .left_y else .right_y))] = y;
    return state;
}

fn pulled(axis: sdl.Axis, pct: f32) sdl.State {
    var state: sdl.State = .{};
    state.axes[@backingInt(axis)] = @intFromFloat(@round(pct / 100 * full));
    return state;
}

const around = [8][]const input.Input{
    &.{.lstick_right},
    &.{ .lstick_up, .lstick_right },
    &.{.lstick_up},
    &.{ .lstick_up, .lstick_left },
    &.{.lstick_left},
    &.{ .lstick_down, .lstick_left },
    &.{.lstick_down},
    &.{ .lstick_down, .lstick_right },
};

fn expectLeft(a: *Analog, degrees: f32, pct: f32, want: []const input.Input) !void {
    try testing.expectEqual(input.Set.initMany(want), a.update(pushed(.left, degrees, pct), .{}));
}

test "a stick gives each of eight directions, up to the line on both sides" {
    for (around, 0..) |want, n| {
        const center = @as(f32, @floatFromInt(n)) * 45;
        for ([_]f32{ -22, 0, 22 }) |off| {
            var fresh: Analog = .{};
            try expectLeft(&fresh, center + off, 80, want);
        }
    }
}

test "the right stick has its own inputs" {
    var a: Analog = .{};
    try testing.expectEqual(input.Set.initMany(&.{ .rstick_up, .rstick_left }), a.update(pushed(.right, 135, 80), .{}));
    try testing.expectEqual(input.Set.initOne(.rstick_down), a.update(pushed(.right, 270, 80), .{}));
}

test "a raw axis pushed down or right is positive" {
    var a: Analog = .{};
    var state: sdl.State = .{};
    state.axes[@backingInt(sdl.Axis.left_y)] = std.math.maxInt(i16);
    try testing.expectEqual(input.Set.initOne(.lstick_down), a.update(state, .{}));
    state.axes[@backingInt(sdl.Axis.left_y)] = std.math.minInt(i16);
    try testing.expectEqual(input.Set.initOne(.lstick_up), a.update(state, .{}));
}

test "the threshold is a circle: diagonals need no more push than straight directions" {
    for ([_]u8{ 10, 50, 90 }) |threshold| {
        for (0..8) |n| {
            const degrees = @as(f32, @floatFromInt(n)) * 45;
            const at: f32 = @floatFromInt(threshold);
            var a: Analog = .{};
            try testing.expectEqual(0, a.update(pushed(.left, degrees, at - 0.5), .{ .stick = threshold }).count());
            try testing.expectEqual(input.Set.initMany(around[n]), a.update(pushed(.left, degrees, at + 0.5), .{ .stick = threshold }));
        }
    }
}

test "a stick that jitters at its threshold presses once and releases below it" {
    var a: Analog = .{};
    try expectLeft(&a, 90, 49, &.{});
    try expectLeft(&a, 90, 51, &.{.lstick_up});
    for (0..4) |_| {
        try expectLeft(&a, 90, 46, &.{.lstick_up});
        try expectLeft(&a, 90, 51, &.{.lstick_up});
    }
    try expectLeft(&a, 90, 44, &.{});
    for (0..4) |_| {
        try expectLeft(&a, 90, 44, &.{});
        try expectLeft(&a, 90, 49, &.{});
    }
}

test "a stick that jitters on the line between two directions keeps the first" {
    for (0..8) |n| {
        const line = @as(f32, @floatFromInt(n)) * 45 + 22.5;
        const before = around[n];
        const after = around[(n + 1) % 8];
        var a: Analog = .{};
        try expectLeft(&a, line - 2, 80, before);
        for (0..4) |_| {
            try expectLeft(&a, line + 4, 80, before);
            try expectLeft(&a, line - 4, 80, before);
        }
        try expectLeft(&a, line + 6, 80, after);
        for (0..4) |_| {
            try expectLeft(&a, line - 4, 80, after);
            try expectLeft(&a, line + 4, 80, after);
        }
        try expectLeft(&a, line - 6, 80, before);
    }
}

test "a stick flicked to the other side changes at once" {
    var a: Analog = .{};
    try expectLeft(&a, 0, 100, &.{.lstick_right});
    try expectLeft(&a, 180, 100, &.{.lstick_left});
    try expectLeft(&a, 315, 100, &.{ .lstick_down, .lstick_right });
}

test "triggers press at their threshold and release below it, each its own" {
    for ([_]struct { sdl.Axis, input.Input }{ .{ .left_trigger, .l2 }, .{ .right_trigger, .r2 } }) |t| {
        var a: Analog = .{};
        const steps = [_]struct { f32, bool }{ .{ 0, false }, .{ 24, false }, .{ 26, true }, .{ 21, true }, .{ 26, true }, .{ 19, false }, .{ 24, false }, .{ 100, true }, .{ 0, false } };
        for (steps) |s| {
            const want: input.Set = if (s[1]) .initOne(t[1]) else .empty;
            try testing.expectEqual(want, a.update(pulled(t[0], s[0]), .{}));
        }
    }
}

test "a trigger that is a plain button works at every threshold" {
    for ([_]u8{ 10, 25, 90 }) |threshold| {
        var a: Analog = .{};
        for (0..2) |_| {
            try testing.expect(a.update(pulled(.left_trigger, 100), .{ .trigger = threshold }).contains(.l2));
            try testing.expectEqual(0, a.update(pulled(.left_trigger, 0), .{ .trigger = threshold }).count());
        }
    }
}
