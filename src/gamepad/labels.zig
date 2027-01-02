const std = @import("std");
const sdl = @import("sdl.zig");
const inputs = @import("input.zig");
const Input = inputs.Input;

pub const Style = enum { symbols, words };

pub const Color = enum { blue, red, pink, green, yellow };

pub const Model = enum {
    unknown,
    ps3,
    ps4,
    ps5,
    xbox360,
    xbox,
    nintendo_switch,
    gamecube,
    snes,
    nes,
    n64,
    genesis,
};

pub const Labels = struct {
    model: Model = .unknown,
    face: sdl.Face = .{},
    numbers: Numbers = .initFill(0),

    pub const positions: Labels = .{};

    pub fn of(d: *const sdl.Description, name: []const u8, vendor: u16, product: u16) Labels {
        const model = modelOf(d, name, vendor, product);
        var l: Labels = .{ .model = model, .face = if (model == .snes) snes_face else d.face };
        for (std.enums.values(Input)) |i| l.numbers.set(i, switch (i) {
            .l2 => d.left_trigger,
            .r2 => d.right_trigger,
            else => if (inputs.toButton(i)) |b| d.buttons[@backingInt(b)] else 0,
        });
        return l;
    }

    pub fn text(l: *const Labels, i: Input, style: Style) []const u8 {
        if (style == .symbols) if (withArrow(i)) |t| return t;
        if (i.isNumbered() or isDirection(i)) return i.label();
        if (l.model == .unknown) {
            const n = l.numbers.get(i);
            return if (n > 0) number_names[n] else i.label();
        }
        return l.printed(i, style) orelse i.label();
    }

    pub fn color(l: *const Labels, i: Input) ?Color {
        if (l.model == .n64) return switch (i) {
            .south => .blue,
            .east => .green,
            .west, .north, .select, .misc2 => .yellow,
            else => null,
        };
        const face = l.faceOf(i) orelse return null;
        return switch (l.model) {
            .ps3, .ps4, .ps5 => switch (face) {
                .cross => .blue,
                .circle => .red,
                .square => .pink,
                .triangle => .green,
                else => null,
            },
            .xbox360, .xbox => switch (face) {
                .a => .green,
                .b => .red,
                .x => .blue,
                .y => .yellow,
                else => null,
            },
            .gamecube => switch (face) {
                .a => .green,
                .b => .red,
                else => null,
            },
            else => null,
        };
    }

    fn faceOf(l: *const Labels, i: Input) ?sdl.FaceLabel {
        return switch (i) {
            .south => l.face.south,
            .east => l.face.east,
            .west => l.face.west,
            .north => l.face.north,
            else => null,
        };
    }

    fn printed(l: *const Labels, i: Input, style: Style) ?[]const u8 {
        const words = style == .words;
        switch (l.model) {
            .n64 => switch (i) {
                .west => return if (words) "C down" else "C↓",
                .north => return if (words) "C left" else "C←",
                .select => return if (words) "C up" else "C↑",
                .misc2 => return if (words) "C right" else "C→",
                else => {},
            },
            .nes => if (i == .west or i == .north) return null,
            else => {},
        }
        if (l.faceOf(i)) |face| return switch (face) {
            .unknown => null,
            .a => "A",
            .b => "B",
            .x => "X",
            .y => "Y",
            .cross => if (words) "Cross" else "✕",
            .circle => if (words) "Circle" else "○",
            .square => if (words) "Square" else "□",
            .triangle => if (words) "Triangle" else "△",
        };
        return switch (l.model) {
            .unknown => unreachable,
            .ps3, .ps4, .ps5 => switch (i) {
                .l1 => "L1",
                .r1 => "R1",
                .l2 => "L2",
                .r2 => "R2",
                .l3 => "L3",
                .r3 => "R3",
                .select => switch (l.model) {
                    .ps3 => "Select",
                    .ps4 => "Share",
                    else => "Create",
                },
                .start => if (l.model == .ps3) "Start" else "Options",
                .guide => "PS",
                .misc => "Mic",
                else => null,
            },
            .xbox360, .xbox => switch (i) {
                .l1 => "LB",
                .r1 => "RB",
                .l2 => "LT",
                .r2 => "RT",
                .l3 => "LS",
                .r3 => "RS",
                .select => if (l.model == .xbox360) "Back" else "View",
                .start => if (l.model == .xbox360) "Start" else "Menu",
                .guide => "Xbox",
                .misc => "Share",
                else => null,
            },
            .nintendo_switch => switch (i) {
                .l1 => "L",
                .r1 => "R",
                .l2 => "ZL",
                .r2 => "ZR",
                .l3 => "LS",
                .r3 => "RS",
                .select => if (words) "Minus" else "−",
                .start => if (words) "Plus" else "+",
                .guide => "Home",
                .misc => "Capture",
                else => null,
            },
            .gamecube => switch (i) {
                .r1 => "Z",
                .l2 => "L",
                .r2 => "R",
                .start => "Start",
                else => null,
            },
            .snes => switch (i) {
                .l1 => "L",
                .r1 => "R",
                .l2 => "ZL",
                .r2 => "ZR",
                .select => "Select",
                .start => "Start",
                else => null,
            },
            .nes => switch (i) {
                .l1 => "L",
                .r1 => "R",
                .select => "Select",
                .start => "Start",
                else => null,
            },
            .n64 => switch (i) {
                .l1 => "L",
                .r1 => "R",
                .l2 => "Z",
                .r2 => "ZR",
                .start => "Start",
                .guide => "Home",
                .misc => "Capture",
                else => null,
            },
            .genesis => switch (i) {
                .l1 => "Z",
                .r1 => "C",
                .r2 => "Mode",
                .start => "Start",
                .guide => "Home",
                .misc => "Capture",
                else => null,
            },
        };
    }
};

const Numbers = std.EnumArray(Input, u8);

const number_names: [256][]const u8 = blk: {
    @setEvalBranchQuota(100_000);
    var names: [256][]const u8 = undefined;
    for (&names, 0..) |*n, i| n.* = std.fmt.comptimePrint("j{d:0>2}", .{i});
    break :blk names;
};

const snes_face: sdl.Face = .{ .south = .b, .east = .a, .west = .y, .north = .x };

const nintendo = 0x057e;

const snes_clones = [_][2]u16{
    .{ 0x0583, 0x2060 },
    .{ 0x1235, 0xab20 },
    .{ 0x12bd, 0xd015 },
    .{ 0x2820, 0x0009 },
};

fn modelOf(d: *const sdl.Description, name: []const u8, vendor: u16, product: u16) Model {
    const in_sdl_order = d.driver == 'h' or d.driver == 'v';
    if (vendor == nintendo) {
        const genesis = product == 0x201e or std.mem.find(u8, name, "Genesis") != null;
        if (genesis) return if (in_sdl_order) .genesis else .unknown;
        if (product == 0x2019) return if (in_sdl_order) .n64 else .unknown;
        if (product == 0x2017) return .snes;
        if (std.mem.find(u8, name, "NES Controller") != null) return .nes;
    }
    for (snes_clones) |id| if (vendor == id[0] and product == id[1]) return .snes;
    return switch (d.type) {
        .ps3 => .ps3,
        .ps4 => .ps4,
        .ps5 => .ps5,
        .xbox360 => .xbox360,
        .xbox_one => .xbox,
        .switch_pro, .joycon_pair => .nintendo_switch,
        .gamecube => .gamecube,
        .unknown, .standard, .joycon_left, .joycon_right, .steam, _ => .unknown,
    };
}

fn isDirection(i: Input) bool {
    return withArrow(i) != null;
}

fn withArrow(i: Input) ?[]const u8 {
    return switch (i) {
        .dpup => "D-pad ↑",
        .dpdown => "D-pad ↓",
        .dpleft => "D-pad ←",
        .dpright => "D-pad →",
        .lstick_up => "L-stick ↑",
        .lstick_down => "L-stick ↓",
        .lstick_left => "L-stick ←",
        .lstick_right => "L-stick →",
        .rstick_up => "R-stick ↑",
        .rstick_down => "R-stick ↓",
        .rstick_left => "R-stick ←",
        .rstick_right => "R-stick →",
        .hat1_up => "Hat 1 ↑",
        .hat1_right => "Hat 1 →",
        .hat1_down => "Hat 1 ↓",
        .hat1_left => "Hat 1 ←",
        .hat2_up => "Hat 2 ↑",
        .hat2_right => "Hat 2 →",
        .hat2_down => "Hat 2 ↓",
        .hat2_left => "Hat 2 ←",
        .hat3_up => "Hat 3 ↑",
        .hat3_right => "Hat 3 →",
        .hat3_down => "Hat 3 ↓",
        .hat3_left => "Hat 3 ←",
        .hat4_up => "Hat 4 ↑",
        .hat4_right => "Hat 4 →",
        .hat4_down => "Hat 4 ↓",
        .hat4_left => "Hat 4 ←",
        else => null,
    };
}

pub const for_tests = struct {
    pub const Known = struct { model: Model, id: sdl.Virtual.Identity };

    pub const known = [_]Known{
        .{ .model = .ps3, .id = .{ .name = "PS3 Controller", .vendor = 0x054c, .product = 0x0268 } },
        .{ .model = .ps4, .id = .{ .name = "DualShock 4", .vendor = 0x054c, .product = 0x09cc } },
        .{ .model = .ps5, .id = .{ .name = "DualSense", .vendor = 0x054c, .product = 0x0ce6 } },
        .{ .model = .xbox360, .id = .{ .name = "Xbox 360 Controller", .vendor = 0x045e, .product = 0x028e } },
        .{ .model = .xbox, .id = .{ .name = "Xbox Series X Controller", .vendor = 0x045e, .product = 0x0b13 } },
        .{ .model = .nintendo_switch, .id = .{ .name = "Nintendo Switch Pro Controller", .vendor = nintendo, .product = 0x2009 } },
        .{ .model = .nintendo_switch, .id = .{ .name = "Nintendo Switch Joy-Con (L/R)", .vendor = nintendo, .product = 0x2008 } },
        .{ .model = .gamecube, .id = .{ .name = "Nintendo GameCube Controller", .vendor = nintendo, .product = 0x0337 } },
        .{ .model = .snes, .id = .{ .name = "Nintendo SNES Controller", .vendor = nintendo, .product = 0x2017 } },
        .{ .model = .snes, .id = .{ .name = "iBuffalo SNES Controller", .vendor = 0x0583, .product = 0x2060 } },
        .{ .model = .nes, .id = .{ .name = "Nintendo NES Controller (L)", .vendor = nintendo, .product = 0x2007 } },
        .{ .model = .n64, .id = .{ .name = "Nintendo N64 Controller", .vendor = nintendo, .product = 0x2019 } },
        .{ .model = .genesis, .id = .{ .name = "Nintendo SEGA Genesis Controller", .vendor = nintendo, .product = 0x201e } },
        .{ .model = .unknown, .id = .{ .name = "Nintendo Switch Joy-Con (R)", .vendor = nintendo, .product = 0x2007 } },
        .{ .model = .unknown, .id = .{ .name = "Test Pad", .vendor = 0x1234, .product = 0x5678 } },
    };

    pub fn sample(model: Model) Labels {
        const face: sdl.Face = switch (model) {
            .ps3, .ps4, .ps5 => .{ .south = .cross, .east = .circle, .west = .square, .north = .triangle },
            .nintendo_switch, .snes => snes_face,
            .gamecube => .{ .south = .a, .east = .x, .west = .b, .north = .y },
            else => .{ .south = .a, .east = .b, .west = .x, .north = .y },
        };
        var l: Labels = .{ .model = model, .face = face };
        for (inputs.positions, 1..) |i, n| l.numbers.set(i, @intCast(n));
        return l;
    }
};

const testing = std.testing;
const term_text = @import("../term/text.zig");

fn expectLabels(l: Labels, style: Style, want: []const struct { Input, []const u8 }) !void {
    for (want) |w| testing.expectEqualStrings(w[1], l.text(w[0], style)) catch |err| {
        std.debug.print("{t} {t}\n", .{ l.model, w[0] });
        return err;
    };
}

test "each model's labels are those printed on it" {
    const sample = for_tests.sample;
    try expectLabels(sample(.ps3), .symbols, &.{ .{ .south, "✕" }, .{ .east, "○" }, .{ .west, "□" }, .{ .north, "△" }, .{ .select, "Select" }, .{ .start, "Start" }, .{ .guide, "PS" } });
    try expectLabels(sample(.ps4), .symbols, &.{ .{ .l1, "L1" }, .{ .r3, "R3" }, .{ .select, "Share" }, .{ .start, "Options" } });
    try expectLabels(sample(.ps5), .symbols, &.{ .{ .select, "Create" }, .{ .start, "Options" }, .{ .misc, "Mic" }, .{ .touchpad, "Touchpad" } });
    try expectLabels(sample(.xbox360), .symbols, &.{ .{ .south, "A" }, .{ .select, "Back" }, .{ .start, "Start" } });
    try expectLabels(sample(.xbox), .symbols, &.{ .{ .east, "B" }, .{ .west, "X" }, .{ .north, "Y" }, .{ .l1, "LB" }, .{ .r2, "RT" }, .{ .l3, "LS" }, .{ .select, "View" }, .{ .start, "Menu" }, .{ .guide, "Xbox" }, .{ .misc, "Share" } });
    try expectLabels(sample(.nintendo_switch), .symbols, &.{ .{ .south, "B" }, .{ .east, "A" }, .{ .west, "Y" }, .{ .north, "X" }, .{ .l2, "ZL" }, .{ .select, "−" }, .{ .start, "+" }, .{ .guide, "Home" }, .{ .misc, "Capture" } });
    try expectLabels(sample(.gamecube), .symbols, &.{ .{ .east, "X" }, .{ .west, "B" }, .{ .l1, "L1" }, .{ .r1, "Z" }, .{ .l2, "L" }, .{ .r2, "R" }, .{ .select, "Select" } });
    try expectLabels(sample(.snes), .symbols, &.{ .{ .south, "B" }, .{ .north, "X" }, .{ .l1, "L" }, .{ .r2, "ZR" }, .{ .l3, "L3" } });
    try expectLabels(sample(.nes), .symbols, &.{ .{ .south, "A" }, .{ .east, "B" }, .{ .west, "West" }, .{ .north, "North" }, .{ .select, "Select" } });
    try expectLabels(sample(.n64), .symbols, &.{ .{ .south, "A" }, .{ .east, "B" }, .{ .west, "C↓" }, .{ .north, "C←" }, .{ .select, "C↑" }, .{ .misc2, "C→" }, .{ .l2, "Z" }, .{ .r2, "ZR" } });
    try expectLabels(sample(.genesis), .symbols, &.{ .{ .south, "A" }, .{ .west, "X" }, .{ .l1, "Z" }, .{ .r1, "C" }, .{ .r2, "Mode" }, .{ .l2, "L2" }, .{ .select, "Select" } });
}

test "with words instead of symbols, every label is ASCII" {
    const sample = for_tests.sample;
    try expectLabels(sample(.ps5), .words, &.{ .{ .south, "Cross" }, .{ .east, "Circle" }, .{ .west, "Square" }, .{ .north, "Triangle" }, .{ .dpup, "D-pad up" } });
    try expectLabels(sample(.nintendo_switch), .words, &.{ .{ .select, "Minus" }, .{ .start, "Plus" }, .{ .lstick_left, "L-stick left" } });
    try expectLabels(sample(.n64), .words, &.{ .{ .west, "C down" }, .{ .misc2, "C right" } });
    for (std.enums.values(Model)) |m| for (std.enums.values(Input)) |i| {
        for (sample(m).text(i, .words)) |c| try testing.expect(std.ascii.isPrint(c));
    };
}

test "an unknown model shows numbers, and names for directions and what has no number" {
    var l = for_tests.sample(.unknown);
    l.numbers.set(.south, 1);
    l.numbers.set(.start, 12);
    l.numbers.set(.r3, 255);
    l.numbers.set(.l2, 0);
    try expectLabels(l, .symbols, &.{ .{ .south, "j01" }, .{ .start, "j12" }, .{ .r3, "j255" }, .{ .l2, "L2" }, .{ .dpup, "D-pad ↑" }, .{ .rstick_down, "R-stick ↓" } });
    try expectLabels(l, .words, &.{ .{ .south, "j01" }, .{ .dpup, "D-pad up" } });
    for (std.enums.values(Input)) |i| try testing.expectEqualStrings(i.label(), Labels.positions.text(i, .words));
}

test "no model has one label twice, and every label fits its column" {
    for (std.enums.values(Model)) |m| {
        const l = for_tests.sample(m);
        for ([_]Style{ .symbols, .words }) |style| for (std.enums.values(Input), 0..) |a, n| {
            if (m == .unknown and a.isNumbered()) continue;
            try testing.expect(term_text.width(l.text(a, style)) <= inputs.longest_label);
            try testing.expect(l.text(a, style).len <= inputs.longest_label);
            for (std.enums.values(Input)[n + 1 ..]) |b| if (m != .unknown or !b.isNumbered()) try testing.expect(!std.mem.eql(u8, l.text(a, style), l.text(b, style)));
        };
    }
}

test "numbered inputs are shown by number on every model" {
    for (std.enums.values(Model)) |m| {
        try expectLabels(for_tests.sample(m), .symbols, &.{ .{ .j03, "j03" }, .{ .@"axis1+", "Axis 1+" }, .{ .hat2_left, "Hat 2 ←" } });
        try expectLabels(for_tests.sample(m), .words, &.{ .{ .j03, "j03" }, .{ .@"axis1-", "Axis 1-" }, .{ .hat2_left, "Hat 2 left" } });
        for (inputs.numbered) |i| try testing.expectEqual(null, for_tests.sample(m).color(i));
    }
}

test "the brand's colors" {
    const sample = for_tests.sample;
    try testing.expectEqual(.blue, sample(.ps4).color(.south));
    try testing.expectEqual(.red, sample(.ps4).color(.east));
    try testing.expectEqual(.pink, sample(.ps4).color(.west));
    try testing.expectEqual(.green, sample(.ps4).color(.north));
    try testing.expectEqual(.green, sample(.xbox).color(.south));
    try testing.expectEqual(.yellow, sample(.xbox).color(.north));
    try testing.expectEqual(.red, sample(.gamecube).color(.west));
    try testing.expectEqual(null, sample(.gamecube).color(.east));
    try testing.expectEqual(.yellow, sample(.n64).color(.misc2));
    try testing.expectEqual(.blue, sample(.n64).color(.south));
    for ([_]Model{ .unknown, .nintendo_switch, .snes, .nes, .genesis }) |m| {
        for (std.enums.values(Input)) |i| try testing.expectEqual(null, sample(m).color(i));
    }
    try testing.expectEqual(null, sample(.xbox).color(.l1));
}

test "N64 and Genesis buttons are numbered where SDL doesn't order them" {
    const evdev: sdl.Description = .{ .type = .standard };
    const hidapi: sdl.Description = .{ .type = .standard, .driver = 'h' };
    try testing.expectEqual(.unknown, modelOf(&evdev, "Nintendo N64 Controller", nintendo, 0x2019));
    try testing.expectEqual(.n64, modelOf(&hidapi, "Nintendo N64 Controller", nintendo, 0x2019));
    try testing.expectEqual(.unknown, modelOf(&evdev, "Nintendo SEGA Genesis Controller", nintendo, 0x2017));
    try testing.expectEqual(.genesis, modelOf(&hidapi, "Nintendo SEGA Genesis Controller", nintendo, 0x201e));
    try testing.expectEqual(.snes, modelOf(&evdev, "Nintendo SNES Controller", nintendo, 0x2017));
    try testing.expectEqual(.nes, modelOf(&evdev, "Nintendo NES Controller (R)", nintendo, 0x2007));
}

fn virtualModels() !void {
    try sdl.start(.virtual_only);
    defer sdl.stop();
    for (for_tests.known) |k| {
        const virtual: sdl.Virtual = try .attach(k.id);
        sdl.poll();
        const gamepad: sdl.Gamepad = try .open(virtual.id);
        const l = gamepad.labels();
        gamepad.close();
        try virtual.detach();
        sdl.poll();
        errdefer std.debug.print("{s}\n", .{k.id.name});
        try testing.expectEqual(k.model, l.model);
        const want = for_tests.sample(k.model);
        for ([_]Input{ .south, .east, .west, .north }) |i| {
            if (k.model == .unknown)
                try testing.expectEqual(@backingInt(inputs.toButton(i).?) + @as(u8, 1), l.numbers.get(i))
            else
                try testing.expectEqualStrings(want.text(i, .words), l.text(i, .words));
        }
    }
}

test "SDL tells each model by its ids and name" {
    try sdl.for_tests.onAnotherThread(virtualModels);
}

fn mappedNumbers() !void {
    try sdl.start(.virtual_only);
    defer sdl.stop();
    const virtual: sdl.Virtual = try .attach(.{ .name = "Mapped Pad", .vendor = 0x1234, .product = 0x5678 });
    defer virtual.detach() catch {};
    sdl.poll();
    try sdl.for_tests.map(virtual.id, "Mapped Pad,a:b2,b:b0,start:b11,lefttrigger:b6,righttrigger:a5,x:a3,");
    const gamepad: sdl.Gamepad = try .open(virtual.id);
    defer gamepad.close();
    const l = gamepad.labels();
    try expectLabels(l, .words, &.{ .{ .south, "j03" }, .{ .east, "j01" }, .{ .start, "j12" }, .{ .l2, "j07" }, .{ .r2, "R2" }, .{ .west, "West" }, .{ .l1, "L1" } });
}

test "numbers are those of the gamepad's own buttons, whatever position they are mapped to" {
    try sdl.for_tests.onAnotherThread(mappedNumbers);
}
