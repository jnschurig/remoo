const std = @import("std");
const host = @import("../libretro/host.zig");
const map = @import("../controls/map.zig");
const input = @import("../gamepad/input.zig");

const Input = input.Input;

const PadInput = @This();

pub const Buttons = [map.max_controllers]host.Buttons;

const first_repeat_ns: i96 = 400 * std.time.ns_per_ms;
const next_repeat_ns: i96 = 80 * std.time.ns_per_ms;

held: [map.max_controllers]input.Set = @splat(.empty),
repeating: ?Repeating = null,

const Repeating = struct {
    function: map.Function,
    port: ?u8,
    input: Input,
    at: i96,
};

pub fn hold(p: *PadInput, port: u8, i: Input) void {
    p.held[port].insert(i);
}

pub fn release(p: *PadInput, port: ?u8, i: Input) void {
    if (port) |n| p.held[n].remove(i);
    if (p.repeating) |r| if (r.port == port and r.input == i) {
        p.repeating = null;
    };
}

pub fn releaseController(p: *PadInput, port: ?u8) void {
    if (port) |n| p.held[n] = .empty;
    if (p.repeating) |r| if (r.port == port) {
        p.repeating = null;
    };
}

pub fn releaseAll(p: *PadInput) void {
    p.* = .{};
}

pub fn pressInto(p: *const PadInput, mapping: *const map.Mapping, buttons: *Buttons) void {
    for (&p.held, buttons, 0..) |*set, *b, port| {
        var it = set.iterator();
        while (it.next()) |i| if (mapping.padButton(@intCast(port), i)) |btn| {
            b[@backingInt(btn)] = true;
        };
    }
}

pub fn repeat(p: *PadInput, f: map.Function, port: ?u8, i: Input, now: i96) void {
    switch (f) {
        .step, .volume_up, .volume_down => p.repeating = .{ .function = f, .port = port, .input = i, .at = now + first_repeat_ns },
        .mode, .pause, .faster, .slower, .normal_speed, .quick_save, .quick_load, .mute => {},
    }
}

pub fn due(p: *PadInput, now: i96) ?map.Function {
    const r = if (p.repeating) |*r| r else return null;
    if (now < r.at) return null;
    r.at = now + next_repeat_ns;
    return r.function;
}

pub fn nextDeadline(p: *const PadInput) ?i96 {
    return if (p.repeating) |r| r.at else null;
}

const testing = std.testing;
const pad_layout = @import("../testing/pad_layout.zig");
const ms = std.time.ns_per_ms;

fn buttonsOf(p: *const PadInput) Buttons {
    var b: Buttons = @splat(@splat(false));
    p.pressInto(&pad_layout.mapping(.snes), &b);
    return b;
}

test "held inputs press each controller's buttons; one past the system's controllers does nothing" {
    var p: PadInput = .{};
    p.hold(0, .south);
    p.hold(1, .lstick_up);
    p.hold(1, .guide);
    p.hold(5, .south);
    const b = buttonsOf(&p);
    try testing.expect(b[0][@backingInt(map.Button.b)]);
    try testing.expect(b[1][@backingInt(map.Button.up)]);
    var n: usize = 0;
    for (b) |port| n += std.mem.countScalar(bool, &port, true);
    try testing.expectEqual(2, n);
}

test "two inputs on one button: it stays down until both are released" {
    var p: PadInput = .{};
    p.hold(0, .dpup);
    p.hold(0, .lstick_up);
    p.release(0, .dpup);
    try testing.expect(buttonsOf(&p)[0][@backingInt(map.Button.up)]);
    p.release(0, .lstick_up);
    try testing.expect(!buttonsOf(&p)[0][@backingInt(map.Button.up)]);
}

test "repeats: after 400 ms, then every 80 ms, with no burst after a late turn" {
    var p: PadInput = .{};
    p.repeat(.volume_up, 0, .rstick_up, 0);
    try testing.expectEqual(null, p.due(399 * ms));
    try testing.expectEqual(400 * ms, p.nextDeadline().?);
    try testing.expectEqual(map.Function.volume_up, p.due(400 * ms).?);
    try testing.expectEqual(null, p.due(479 * ms));
    try testing.expectEqual(map.Function.volume_up, p.due(900 * ms).?);
    try testing.expectEqual(null, p.due(901 * ms));
    try testing.expectEqual(980 * ms, p.nextDeadline().?);
}

test "only the input that started a repeat ends it" {
    var p: PadInput = .{};
    p.repeat(.step, null, .l3, 0);
    p.repeat(.mute, 0, .r3, 0);
    p.release(0, .l3);
    p.release(null, .r3);
    p.releaseController(1);
    try testing.expect(p.nextDeadline() != null);
    p.release(null, .l3);
    try testing.expectEqual(null, p.nextDeadline());
    p.repeat(.step, 1, .l3, 0);
    p.releaseController(1);
    try testing.expectEqual(null, p.nextDeadline());
    for (std.enums.values(map.Function)) |f| {
        p.releaseAll();
        p.repeat(f, 0, .l3, 0);
        try testing.expectEqual(f == .step or f == .volume_up or f == .volume_down, p.nextDeadline() != null);
    }
}
