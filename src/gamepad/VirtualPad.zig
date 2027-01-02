const std = @import("std");
const builtin = @import("builtin");
const sdl = @import("sdl.zig");
const inputs = @import("input.zig");
const Input = inputs.Input;

const log = std.log.scoped(.gamepad);

const VirtualPad = @This();

virtual: sdl.Virtual,

const joystick_buttons = 40;
const pushed = std.math.maxInt(i16);
const pulled_back = std.math.minInt(i16);

pub fn connect(identity: sdl.Virtual.Identity) sdl.Error!VirtualPad {
    return .{ .virtual = try .attach(identity) };
}

pub fn connectJoystick(identity: sdl.Virtual.Identity) sdl.Error!VirtualPad {
    return .{ .virtual = try .attachJoystick(identity, joystick_buttons) };
}

pub fn disconnect(p: VirtualPad) sdl.Error!void {
    try p.virtual.detach();
}

pub fn set(p: VirtualPad, input: Input, down: bool) sdl.Error!void {
    const v = p.virtual;
    if (input.isNumbered()) return p.setNumbered(input, down);
    switch (input) {
        .l2 => try v.setAxis(.left_trigger, if (down) pushed else pulled_back),
        .r2 => try v.setAxis(.right_trigger, if (down) pushed else pulled_back),
        .lstick_up => try v.setAxis(.left_y, if (down) pulled_back else 0),
        .lstick_down => try v.setAxis(.left_y, if (down) pushed else 0),
        .lstick_left => try v.setAxis(.left_x, if (down) pulled_back else 0),
        .lstick_right => try v.setAxis(.left_x, if (down) pushed else 0),
        .rstick_up => try v.setAxis(.right_y, if (down) pulled_back else 0),
        .rstick_down => try v.setAxis(.right_y, if (down) pushed else 0),
        .rstick_left => try v.setAxis(.right_x, if (down) pulled_back else 0),
        .rstick_right => try v.setAxis(.right_x, if (down) pushed else 0),
        else => try v.setButton(inputs.toButton(input).?, down),
    }
}

fn setNumbered(p: VirtualPad, input: Input, down: bool) sdl.Error!void {
    const v = p.virtual;
    for (0..inputs.max_buttons) |n| if (input == inputs.numberedButton(n)) return v.setNumberedButton(n, down);
    for (0..inputs.max_axes) |n| for (std.enums.values(inputs.AxisEnd)) |end| {
        if (input != inputs.numberedAxis(n, end)) continue;
        const end_value: i16 = if (end == .positive) pushed else pulled_back;
        return v.setNumberedAxis(n, if (down) end_value else 0);
    };
    for (0..inputs.max_hats) |n| for (std.enums.values(inputs.HatDirection)) |d| {
        if (input == inputs.numberedHat(n, d)) return v.setHat(n, if (down) @as(u8, 1) << @backingInt(d) else 0);
    };
    unreachable;
}

pub const Fifo = struct {
    fd: std.c.fd_t,
    buf: [1024]u8 = undefined,
    len: usize = 0,
    pads: [max_pads]?VirtualPad = @splat(null),

    const max_pads = 9;
    const vendor = 0x1209;

    pub fn open(path: [:0]const u8) error{OpenFailed}!Fifo {
        if (builtin.os.tag == .windows) return error.OpenFailed;
        const fd = std.c.open(path, .{ .ACCMODE = .RDONLY, .NONBLOCK = true, .CLOEXEC = true });
        if (fd < 0) return error.OpenFailed;
        return .{ .fd = fd };
    }

    pub fn close(f: *Fifo) void {
        if (builtin.os.tag != .windows) _ = std.c.close(f.fd);
    }

    pub fn runLine(f: *Fifo) bool {
        const end = std.mem.findScalar(u8, f.buf[0..f.len], '\n') orelse blk: {
            const had = f.len;
            f.fill();
            break :blk std.mem.findScalarPos(u8, f.buf[0..f.len], had, '\n') orelse return false;
        };
        f.run(f.buf[0..end]) catch |err| log.warn("test gamepads: \"{s}\": {t}", .{ f.buf[0..end], err });
        f.len -= end + 1;
        @memmove(f.buf[0..f.len], f.buf[end + 1 ..][0..f.len]);
        return true;
    }

    fn fill(f: *Fifo) void {
        if (builtin.os.tag == .windows) return;
        if (f.len == f.buf.len) f.len = 0;
        const n = std.c.read(f.fd, f.buf[f.len..].ptr, f.buf.len - f.len);
        if (n > 0) f.len += @intCast(n);
    }

    fn run(f: *Fifo, line: []const u8) !void {
        var words = std.mem.tokenizeScalar(u8, line, ' ');
        const Verb = enum { connect, joystick, disconnect, press, release };
        const verb = std.meta.stringToEnum(Verb, words.next() orelse return) orelse return error.UnknownVerb;
        const number = try std.fmt.parseUnsigned(u16, words.next() orelse return error.NoGamepad, 10);
        if (number < 1 or number > max_pads) return error.NoSuchGamepad;
        const slot = &f.pads[number - 1];
        if (verb == .connect or verb == .joystick) {
            if (slot.* != null) return error.AlreadyConnected;
            var name_buf: [64]u8 = undefined;
            const rest = std.mem.trim(u8, words.rest(), " ");
            const name = if (rest.len > 0)
                try std.mem.printSentinel(&name_buf, "{s}", .{rest}, 0)
            else
                try std.mem.printSentinel(&name_buf, "Test Pad {d}", .{number}, 0);
            const identity: sdl.Virtual.Identity = .{ .name = name, .vendor = vendor, .product = number };
            slot.* = if (verb == .connect) try .connect(identity) else try .connectJoystick(identity);
            return;
        }
        const pad = slot.* orelse return error.NotConnected;
        switch (verb) {
            .connect, .joystick => unreachable,
            .disconnect => {
                slot.* = null;
                try pad.disconnect();
            },
            .press, .release => {
                const input = inputs.parse(words.next() orelse return error.NoInput) orelse return error.UnknownInput;
                try pad.set(input, verb == .press);
            },
        }
    }
};

const testing = std.testing;
const Analog = @import("Analog.zig");
const Numbered = @import("Numbered.zig");

fn everyInput() !void {
    try sdl.start(.virtual_only);
    defer sdl.stop();
    const pad: VirtualPad = try .connect(.{});
    sdl.poll();
    const gamepad: sdl.Gamepad = try .open(pad.virtual.id);
    defer gamepad.close();
    var analog: Analog = .{};
    for (inputs.positions) |i| {
        try pad.set(i, true);
        sdl.poll();
        const down = gamepad.read();
        try testing.expectEqual(inputs.Set.initOne(i), inputs.fromButtons(down).unionWith(analog.update(down, .{})));
        try pad.set(i, false);
        sdl.poll();
        const up = gamepad.read();
        try testing.expectEqual(0, inputs.fromButtons(up).unionWith(analog.update(up, .{})).count());
    }
}

test "every input of a virtual gamepad can be pressed and released" {
    try sdl.for_tests.onAnotherThread(everyInput);
}

fn everyNumberedInput() !void {
    try sdl.start(.virtual_only);
    defer sdl.stop();
    const pad: VirtualPad = try .connectJoystick(.{});
    sdl.poll();
    const joystick: sdl.Joystick = try .open(pad.virtual.id);
    defer joystick.close();
    var numbered: Numbered = .{};
    for (inputs.numbered) |i| {
        try pad.set(i, true);
        sdl.poll();
        try testing.expectEqual(inputs.Set.initOne(i), numbered.update(joystick.read(), 50));
        try pad.set(i, false);
        sdl.poll();
        try testing.expectEqual(0, numbered.update(joystick.read(), 50).count());
    }
}

test "every numbered input of a virtual joystick can be pressed and released" {
    try sdl.for_tests.onAnotherThread(everyNumberedInput);
}
