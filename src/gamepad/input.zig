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
    j01,
    j02,
    j03,
    j04,
    j05,
    j06,
    j07,
    j08,
    j09,
    j10,
    j11,
    j12,
    j13,
    j14,
    j15,
    j16,
    j17,
    j18,
    j19,
    j20,
    j21,
    j22,
    j23,
    j24,
    j25,
    j26,
    j27,
    j28,
    j29,
    j30,
    j31,
    j32,
    @"axis1-",
    @"axis1+",
    @"axis2-",
    @"axis2+",
    @"axis3-",
    @"axis3+",
    @"axis4-",
    @"axis4+",
    @"axis5-",
    @"axis5+",
    @"axis6-",
    @"axis6+",
    @"axis7-",
    @"axis7+",
    @"axis8-",
    @"axis8+",
    hat1_up,
    hat1_right,
    hat1_down,
    hat1_left,
    hat2_up,
    hat2_right,
    hat2_down,
    hat2_left,
    hat3_up,
    hat3_right,
    hat3_down,
    hat3_left,
    hat4_up,
    hat4_right,
    hat4_down,
    hat4_left,

    pub fn configName(i: Input) []const u8 {
        return config_names.get(i);
    }

    pub fn label(i: Input) []const u8 {
        return labels.get(i);
    }

    pub fn isNumbered(i: Input) bool {
        return @backingInt(i) >= @backingInt(Input.j01);
    }

    pub fn format(i: Input, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.writeAll(i.configName());
    }
};

pub const Set = std.EnumSet(Input);

pub const max_buttons = 32;
pub const max_axes = 8;
pub const max_hats = 4;

pub const positions = some(false);
pub const numbered = some(true);

fn some(comptime is_numbered: bool) []const Input {
    comptime {
        var list: []const Input = &.{};
        for (std.enums.values(Input)) |i| if (i.isNumbered() == is_numbered) {
            list = list ++ &[_]Input{i};
        };
        return list;
    }
}

pub const AxisEnd = enum { negative, positive };
pub const HatDirection = enum { up, right, down, left };

pub fn isNumberedButton(i: Input) bool {
    return std.mem.findScalar(Input, numbered[0..max_buttons], i) != null;
}

pub fn numberedButton(n: usize) Input {
    std.debug.assert(n < max_buttons);
    return numbered[n];
}

pub fn numberedAxis(n: usize, end: AxisEnd) Input {
    std.debug.assert(n < max_axes);
    return numbered[max_buttons + 2 * n + @backingInt(end)];
}

pub fn numberedHat(n: usize, d: HatDirection) Input {
    std.debug.assert(n < max_hats);
    return numbered[max_buttons + 2 * max_axes + 4 * n + @backingInt(d)];
}

pub const longest_label = blk: {
    var most = 0;
    for (std.enums.values(Input)) |i| most = @max(most, labels.get(i).len);
    break :blk most;
};

const config_names: std.EnumArray(Input, []const u8) = blk: {
    @setEvalBranchQuota(100_000);
    var names: std.EnumArray(Input, []const u8) = undefined;
    for (std.enums.values(Input)) |i| {
        var name: [@tagName(i).len]u8 = @tagName(i)[0..].*;
        std.mem.replaceScalar(u8, &name, '_', '-');
        const done = name;
        names.set(i, &done);
    }
    break :blk names;
};

const labels: std.EnumArray(Input, []const u8) = blk: {
    @setEvalBranchQuota(100_000);
    var all: std.EnumArray(Input, []const u8) = undefined;
    for (positions) |i| all.set(i, @field(position_labels, @tagName(i)));
    for (0..max_buttons) |n| all.set(numberedButton(n), numberedButton(n).configName());
    for (0..max_axes) |n| {
        all.set(numberedAxis(n, .negative), std.fmt.comptimePrint("Axis {d}-", .{n + 1}));
        all.set(numberedAxis(n, .positive), std.fmt.comptimePrint("Axis {d}+", .{n + 1}));
    }
    for (0..max_hats) |n| for (std.enums.values(HatDirection)) |d| {
        all.set(numberedHat(n, d), std.fmt.comptimePrint("Hat {d} {t}", .{ n + 1, d }));
    };
    break :blk all;
};

const position_labels = .{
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
};

pub fn parse(text: []const u8) ?Input {
    for (std.enums.values(Input)) |i| if (std.ascii.eqlIgnoreCase(text, i.configName())) return i;
    return null;
}

pub fn nearest(text: []const u8) ?[]const u8 {
    return suggest.nearest(text, suggestions);
}

const suggestions = blk: {
    var names: []const []const u8 = &.{};
    for (numbered ++ positions) |i| names = names ++ &[_][]const u8{i.configName()};
    break :blk names;
};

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
    try testing.expectEqualStrings("j03", Input.j03.configName());
    try testing.expectEqualStrings("axis1+", Input.@"axis1+".configName());
    try testing.expectEqualStrings("hat4-left", Input.hat4_left.configName());
    for ([_][]const u8{ "j3", "j00", "j33", "axis1", "axis9+", "axis0-", "hat5-up", "hat1" }) |t| try testing.expectEqual(null, parse(t));
    try testing.expectEqual(null, parse("lstick_up"));
    try testing.expectEqual(null, parse(""));
    try testing.expectEqual(null, parse("a"));
}

test "a near miss gets a suggestion" {
    try testing.expectEqualStrings("south", nearest("sotuh").?);
    try testing.expectEqualStrings("lstick-up", nearest("lstick_up").?);
    try testing.expectEqualStrings("dpleft", nearest("dp-left").?);
    try testing.expectEqualStrings("j01", nearest("j1").?);
    try testing.expectEqualStrings("axis2-", nearest("axis2").?);
    try testing.expectEqualStrings("hat1-up", nearest("hat1up").?);
    try testing.expectEqual(null, nearest("triangle"));
}

test "labels differ" {
    for (std.enums.values(Input), 0..) |a, n| {
        for (std.enums.values(Input)[n + 1 ..]) |b| try testing.expect(!std.mem.eql(u8, a.label(), b.label()));
    }
}

test "numbered inputs are counted from 1, each with its direction" {
    try testing.expectEqual(Input.j01, numberedButton(0));
    try testing.expectEqual(Input.j32, numberedButton(31));
    try testing.expectEqual(Input.@"axis1-", numberedAxis(0, .negative));
    try testing.expectEqual(Input.@"axis8+", numberedAxis(7, .positive));
    try testing.expectEqual(Input.hat1_up, numberedHat(0, .up));
    try testing.expectEqual(Input.hat3_down, numberedHat(2, .down));
    try testing.expectEqual(Input.hat4_left, numberedHat(3, .left));
    try testing.expectEqual(Input.misc2, positions[positions.len - 1]);
    try testing.expectEqual(std.enums.values(Input).len, positions.len + numbered.len);
    try testing.expectEqualStrings("j12", Input.j12.label());
    try testing.expectEqualStrings("Axis 2+", Input.@"axis2+".label());
    try testing.expectEqualStrings("Hat 1 right", Input.hat1_right.label());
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
    for (positions) |i| switch (i) {
        .l2, .r2, .lstick_up, .lstick_down, .lstick_left, .lstick_right, .rstick_up, .rstick_down, .rstick_left, .rstick_right => try testing.expect(!all.contains(i)),
        else => try testing.expect(all.contains(i)),
    };
}
