const std = @import("std");
const sdl = @import("sdl.zig");
const suggest = @import("../config/suggest.zig");

pub const Input = enum {
    south,
    east,
    west,
    north,
    dpup,
    dpdown,
    dpleft,
    dpright,
    l1,
    r1,
    l2,
    r2,
    l3,
    r3,
    start,
    select,
    guide,
    lstick_up,
    lstick_down,
    lstick_left,
    lstick_right,
    rstick_up,
    rstick_down,
    rstick_left,
    rstick_right,
    paddle1,
    paddle2,
    paddle3,
    paddle4,
    touchpad,
    misc,
    misc2,

    pub fn configName(i: Input) []const u8 {
        return config_names.get(i);
    }

    pub fn label(i: Input) []const u8 {
        return labels.get(i);
    }

    pub fn format(i: Input, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.writeAll(i.configName());
    }
};

pub const Set = std.EnumSet(Input);

pub const longest_label = blk: {
    var most = 0;
    for (std.enums.values(Input)) |i| most = @max(most, labels.get(i).len);
    break :blk most;
};

const config_names: std.EnumArray(Input, []const u8) = blk: {
    @setEvalBranchQuota(10_000);
    var names: std.EnumArray(Input, []const u8) = undefined;
    for (std.enums.values(Input)) |i| {
        var name: [@tagName(i).len]u8 = @tagName(i)[0..].*;
        std.mem.replaceScalar(u8, &name, '_', '-');
        const done = name;
        names.set(i, &done);
    }
    break :blk names;
};

const labels: std.EnumArray(Input, []const u8) = .init(.{
    .south = "South",
    .east = "East",
    .west = "West",
    .north = "North",
    .dpup = "D-pad up",
    .dpdown = "D-pad down",
    .dpleft = "D-pad left",
    .dpright = "D-pad right",
    .l1 = "L1",
    .r1 = "R1",
    .l2 = "L2",
    .r2 = "R2",
    .l3 = "L3",
    .r3 = "R3",
    .start = "Start",
    .select = "Select",
    .guide = "Guide",
    .lstick_up = "L-stick up",
    .lstick_down = "L-stick down",
    .lstick_left = "L-stick left",
    .lstick_right = "L-stick right",
    .rstick_up = "R-stick up",
    .rstick_down = "R-stick down",
    .rstick_left = "R-stick left",
    .rstick_right = "R-stick right",
    .paddle1 = "Paddle 1",
    .paddle2 = "Paddle 2",
    .paddle3 = "Paddle 3",
    .paddle4 = "Paddle 4",
    .touchpad = "Touchpad",
    .misc = "Misc",
    .misc2 = "Misc 2",
});

pub fn parse(text: []const u8) ?Input {
    for (std.enums.values(Input)) |i| if (std.ascii.eqlIgnoreCase(text, i.configName())) return i;
    return null;
}

pub fn nearest(text: []const u8) ?[]const u8 {
    return suggest.nearest(text, &config_names.values);
}

fn fromButton(b: sdl.Button) ?Input {
    return switch (b) {
        .south => .south,
        .east => .east,
        .west => .west,
        .north => .north,
        .back => .select,
        .guide => .guide,
        .start => .start,
        .left_stick => .l3,
        .right_stick => .r3,
        .left_shoulder => .l1,
        .right_shoulder => .r1,
        .dpad_up => .dpup,
        .dpad_down => .dpdown,
        .dpad_left => .dpleft,
        .dpad_right => .dpright,
        .misc1 => .misc,
        .right_paddle1 => .paddle1,
        .right_paddle2 => .paddle2,
        .left_paddle1 => .paddle3,
        .left_paddle2 => .paddle4,
        .touchpad => .touchpad,
        .misc2 => .misc2,
        .misc3, .misc4, .misc5, .misc6 => null,
    };
}

pub fn toButton(i: Input) ?sdl.Button {
    for (std.enums.values(sdl.Button)) |b| if (fromButton(b) == i) return b;
    return null;
}

pub fn fromButtons(state: sdl.State) Set {
    var set: Set = .empty;
    for (std.enums.values(sdl.Button)) |b| {
        if (state.pressed(b)) if (fromButton(b)) |i| set.insert(i);
    }
    return set;
}

const testing = std.testing;

test "every input's config name parses back, in any case" {
    var upper: [32]u8 = undefined;
    for (std.enums.values(Input)) |i| {
        try testing.expectEqual(i, parse(i.configName()));
        try testing.expectEqual(i, parse(std.ascii.upperString(&upper, i.configName())));
        try testing.expectFmt(i.configName(), "{f}", .{i});
        try testing.expect(i.label().len > 0 and i.label().len <= longest_label);
    }
    try testing.expectEqualStrings("lstick-up", Input.lstick_up.configName());
    try testing.expectEqualStrings("dpup", Input.dpup.configName());
    try testing.expectEqual(null, parse("lstick_up"));
    try testing.expectEqual(null, parse(""));
    try testing.expectEqual(null, parse("a"));
}

test "a near miss gets a suggestion" {
    try testing.expectEqualStrings("south", nearest("sotuh").?);
    try testing.expectEqualStrings("lstick-up", nearest("lstick_up").?);
    try testing.expectEqualStrings("dpleft", nearest("dp-left").?);
    try testing.expectEqual(null, nearest("triangle"));
}

test "labels differ" {
    for (std.enums.values(Input), 0..) |a, n| {
        for (std.enums.values(Input)[n + 1 ..]) |b| try testing.expect(!std.mem.eql(u8, a.label(), b.label()));
    }
}

test "SDL's buttons become inputs, each its own" {
    try testing.expectEqual(Set.empty, fromButtons(.{}));
    var all: Set = .empty;
    for (std.enums.values(sdl.Button)) |b| {
        const got = fromButtons(.{ .buttons = @as(u32, 1) << @backingInt(b) });
        const want = fromButton(b) orelse {
            try testing.expectEqual(0, got.count());
            continue;
        };
        try testing.expectEqual(Set.initOne(want), got);
        try testing.expect(!all.contains(want));
        all.insert(want);
    }
    for (std.enums.values(Input)) |i| switch (i) {
        .l2, .r2, .lstick_up, .lstick_down, .lstick_left, .lstick_right, .rstick_up, .rstick_down, .rstick_left, .rstick_right => try testing.expect(!all.contains(i)),
        else => try testing.expect(all.contains(i)),
    };
}
