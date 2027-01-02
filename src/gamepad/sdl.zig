const std = @import("std");
const Labels = @import("labels.zig").Labels;
const input = @import("input.zig");

const log = std.log.scoped(.gamepad);

const Handle = opaque {};
const JoystickHandle = opaque {};

const LogFn = *const fn (priority: c_int, message: [*:0]const u8) callconv(.c) void;

extern fn remoo_sdl_start(log_fn: LogFn, hardware: bool) callconv(.c) bool;
extern fn remoo_sdl_poll() callconv(.c) void;
extern fn remoo_sdl_read(gamepad: *Handle, state: *State) callconv(.c) void;
extern fn remoo_sdl_read_joystick(joystick: *JoystickHandle, state: *Joystick.State) callconv(.c) void;
extern fn remoo_sdl_describe(gamepad: *Handle, description: *Description) callconv(.c) void;
extern fn remoo_sdl_attach_virtual(name: [*:0]const u8, vendor: u16, product: u16) callconv(.c) u32;
extern fn remoo_sdl_attach_virtual_joystick(name: [*:0]const u8, vendor: u16, product: u16, buttons: u16) callconv(.c) u32;

extern fn SDL_Quit() callconv(.c) void;
extern fn SDL_GetError() callconv(.c) [*:0]const u8;
extern fn SDL_GetPlatform() callconv(.c) [*:0]const u8;
extern fn SDL_LockJoysticks() callconv(.c) void;
extern fn SDL_UnlockJoysticks() callconv(.c) void;
extern fn SDL_DelayNS(ns: u64) callconv(.c) void;
extern fn SDL_free(memory: ?*anyopaque) callconv(.c) void;
extern fn SDL_GetJoysticks(count: *c_int) callconv(.c) ?[*]u32;
extern fn SDL_IsGamepad(id: u32) callconv(.c) bool;
extern fn SDL_OpenGamepad(id: u32) callconv(.c) ?*Handle;
extern fn SDL_CloseGamepad(gamepad: *Handle) callconv(.c) void;
extern fn SDL_GetGamepadNameForID(id: u32) callconv(.c) ?[*:0]const u8;
extern fn SDL_GetJoystickNameForID(id: u32) callconv(.c) ?[*:0]const u8;
extern fn SDL_GetGamepadName(gamepad: *Handle) callconv(.c) ?[*:0]const u8;
extern fn SDL_GetGamepadSerial(gamepad: *Handle) callconv(.c) ?[*:0]const u8;
extern fn SDL_GetGamepadVendor(gamepad: *Handle) callconv(.c) u16;
extern fn SDL_GetGamepadProduct(gamepad: *Handle) callconv(.c) u16;
extern fn SDL_AddGamepadMapping(mapping: [*:0]const u8) callconv(.c) c_int;
extern fn SDL_SetGamepadMapping(id: u32, mapping: [*:0]const u8) callconv(.c) bool;
extern fn SDL_IsJoystickVirtual(id: u32) callconv(.c) bool;
extern fn SDL_GetGamepadJoystick(gamepad: *Handle) callconv(.c) ?*JoystickHandle;
extern fn SDL_GetJoystickName(joystick: *JoystickHandle) callconv(.c) ?[*:0]const u8;
extern fn SDL_OpenJoystick(id: u32) callconv(.c) ?*JoystickHandle;
extern fn SDL_CloseJoystick(joystick: *JoystickHandle) callconv(.c) void;
extern fn SDL_GetJoystickSerial(joystick: *JoystickHandle) callconv(.c) ?[*:0]const u8;
extern fn SDL_GetJoystickVendor(joystick: *JoystickHandle) callconv(.c) u16;
extern fn SDL_GetJoystickProduct(joystick: *JoystickHandle) callconv(.c) u16;
extern fn SDL_GetNumJoystickButtons(joystick: *JoystickHandle) callconv(.c) c_int;
extern fn SDL_GetNumJoystickAxes(joystick: *JoystickHandle) callconv(.c) c_int;
extern fn SDL_GetNumJoystickHats(joystick: *JoystickHandle) callconv(.c) c_int;
extern fn SDL_SetJoystickVirtualButton(joystick: *JoystickHandle, button: c_int, down: bool) callconv(.c) bool;
extern fn SDL_SetJoystickVirtualAxis(joystick: *JoystickHandle, axis: c_int, value: i16) callconv(.c) bool;
extern fn SDL_SetJoystickVirtualHat(joystick: *JoystickHandle, hat: c_int, value: u8) callconv(.c) bool;
extern fn SDL_DetachVirtualJoystick(id: u32) callconv(.c) bool;

pub const Error = error{Sdl};

pub const Id = enum(u32) { _ };

pub const Button = enum(u5) {
    south,
    east,
    west,
    north,
    back,
    guide,
    start,
    left_stick,
    right_stick,
    left_shoulder,
    right_shoulder,
    dpad_up,
    dpad_down,
    dpad_left,
    dpad_right,
    misc1,
    right_paddle1,
    left_paddle1,
    right_paddle2,
    left_paddle2,
    touchpad,
    misc2,
    misc3,
    misc4,
    misc5,
    misc6,
};

pub const Axis = enum(u3) {
    left_x,
    left_y,
    right_x,
    right_y,
    left_trigger,
    right_trigger,
};

pub const State = extern struct {
    buttons: u32 = 0,
    axes: [std.enums.values(Axis).len]i16 = @splat(0),

    pub fn pressed(state: State, button: Button) bool {
        return state.buttons >> @backingInt(button) & 1 != 0;
    }

    pub fn axis(state: State, which: Axis) i16 {
        return state.axes[@backingInt(which)];
    }
};

pub const Type = enum(u8) {
    unknown,
    standard,
    xbox360,
    xbox_one,
    ps3,
    ps4,
    ps5,
    switch_pro,
    joycon_left,
    joycon_right,
    joycon_pair,
    gamecube,
    steam,
    _,
};

pub const FaceLabel = enum(u8) {
    unknown,
    a,
    b,
    x,
    y,
    cross,
    circle,
    square,
    triangle,
};

pub const Face = extern struct {
    south: FaceLabel = .unknown,
    east: FaceLabel = .unknown,
    west: FaceLabel = .unknown,
    north: FaceLabel = .unknown,
};

pub const Description = extern struct {
    type: Type = .unknown,
    driver: u8 = 0,
    face: Face = .{},
    buttons: [std.enums.values(Button).len]u8 = @splat(0),
    left_trigger: u8 = 0,
    right_trigger: u8 = 0,
};

pub const Hardware = enum { real, virtual_only };

var hardware: Hardware = .virtual_only;

pub fn start(which: Hardware) Error!void {
    hardware = which;
    if (!remoo_sdl_start(&toLog, which == .real)) return error.Sdl;
}

pub fn stop() void {
    SDL_Quit();
}

pub fn lastError() []const u8 {
    return std.mem.span(SDL_GetError());
}

pub fn platform() []const u8 {
    return std.mem.span(SDL_GetPlatform());
}

pub fn delay(duration: std.Io.Duration) void {
    SDL_DelayNS(@intCast(duration.nanoseconds));
}

pub fn lock() void {
    SDL_LockJoysticks();
}

pub fn unlock() void {
    SDL_UnlockJoysticks();
}

pub fn poll() void {
    remoo_sdl_poll();
}

pub const Found = struct {
    id: Id,
    kind: Kind,

    pub const Kind = enum { gamepad, joystick };

    pub fn name(f: Found) []const u8 {
        const given = switch (f.kind) {
            .gamepad => SDL_GetGamepadNameForID(@backingInt(f.id)),
            .joystick => SDL_GetJoystickNameForID(@backingInt(f.id)),
        };
        return std.mem.span(given orelse return @tagName(f.kind));
    }
};

pub fn list(buffer: []Found) []Found {
    var count: c_int = 0;
    const ids = SDL_GetJoysticks(&count) orelse return buffer[0..0];
    defer SDL_free(ids);
    var kept: usize = 0;
    for ([_]Found.Kind{ .gamepad, .joystick }) |kind| for (ids[0..@intCast(count)]) |id| {
        if (kept == buffer.len) break;
        if (SDL_IsGamepad(id) != (kind == .gamepad)) continue;
        if (hardware == .virtual_only and !SDL_IsJoystickVirtual(id)) continue;
        buffer[kept] = .{ .id = @fromBackingInt(id), .kind = kind };
        kept += 1;
    };
    return buffer[0..kept];
}

pub fn addMapping(line: [:0]const u8) Error!void {
    if (SDL_AddGamepadMapping(line) < 0) return error.Sdl;
}

pub const Gamepad = struct {
    handle: *Handle,

    pub fn open(id: Id) Error!Gamepad {
        return .{ .handle = SDL_OpenGamepad(@backingInt(id)) orelse return error.Sdl };
    }

    pub fn close(gamepad: Gamepad) void {
        SDL_CloseGamepad(gamepad.handle);
    }

    pub fn name(gamepad: Gamepad) []const u8 {
        return std.mem.span(SDL_GetGamepadName(gamepad.handle) orelse return "gamepad");
    }

    pub fn serial(gamepad: Gamepad) ?[]const u8 {
        return std.mem.span(SDL_GetGamepadSerial(gamepad.handle) orelse return null);
    }

    pub fn vendor(gamepad: Gamepad) u16 {
        return SDL_GetGamepadVendor(gamepad.handle);
    }

    pub fn product(gamepad: Gamepad) u16 {
        return SDL_GetGamepadProduct(gamepad.handle);
    }

    pub fn labels(gamepad: Gamepad) Labels {
        var description: Description = .{};
        remoo_sdl_describe(gamepad.handle, &description);
        return .of(&description, gamepad.deviceName(), gamepad.vendor(), gamepad.product());
    }

    fn deviceName(gamepad: Gamepad) []const u8 {
        const joystick = SDL_GetGamepadJoystick(gamepad.handle) orelse return "";
        return std.mem.span(SDL_GetJoystickName(joystick) orelse return "");
    }

    pub fn read(gamepad: Gamepad) State {
        var state: State = .{};
        remoo_sdl_read(gamepad.handle, &state);
        return state;
    }
};

pub const Joystick = struct {
    handle: *JoystickHandle,

    pub const State = extern struct {
        buttons: u32 = 0,
        axes: [input.max_axes]i16 = @splat(0),
        rest: [input.max_axes]i16 = @splat(0),
        hats: [input.max_hats]u8 = @splat(0),
    };

    pub const Counts = struct { buttons: usize, axes: usize, hats: usize };

    pub fn open(id: Id) Error!Joystick {
        return .{ .handle = SDL_OpenJoystick(@backingInt(id)) orelse return error.Sdl };
    }

    pub fn close(joystick: Joystick) void {
        SDL_CloseJoystick(joystick.handle);
    }

    pub fn name(joystick: Joystick) []const u8 {
        return std.mem.span(SDL_GetJoystickName(joystick.handle) orelse return "joystick");
    }

    pub fn serial(joystick: Joystick) ?[]const u8 {
        return std.mem.span(SDL_GetJoystickSerial(joystick.handle) orelse return null);
    }

    pub fn vendor(joystick: Joystick) u16 {
        return SDL_GetJoystickVendor(joystick.handle);
    }

    pub fn product(joystick: Joystick) u16 {
        return SDL_GetJoystickProduct(joystick.handle);
    }

    pub fn labels(_: Joystick) Labels {
        return .positions;
    }

    pub fn counts(joystick: Joystick) Counts {
        return .{
            .buttons = @intCast(@max(0, SDL_GetNumJoystickButtons(joystick.handle))),
            .axes = @intCast(@max(0, SDL_GetNumJoystickAxes(joystick.handle))),
            .hats = @intCast(@max(0, SDL_GetNumJoystickHats(joystick.handle))),
        };
    }

    pub fn read(joystick: Joystick) Joystick.State {
        var state: Joystick.State = .{};
        remoo_sdl_read_joystick(joystick.handle, &state);
        return state;
    }
};

pub const Device = union(Found.Kind) {
    gamepad: Gamepad,
    joystick: Joystick,

    pub fn open(found: Found) Error!Device {
        return switch (found.kind) {
            .gamepad => .{ .gamepad = try .open(found.id) },
            .joystick => .{ .joystick = try .open(found.id) },
        };
    }

    pub fn close(device: Device) void {
        switch (device) {
            inline else => |d| d.close(),
        }
    }
};

pub const Virtual = struct {
    id: Id,
    joystick: *JoystickHandle,

    pub const Identity = struct {
        name: [:0]const u8 = "Virtual Gamepad",
        vendor: u16 = 0,
        product: u16 = 0,
    };

    pub fn attach(identity: Identity) Error!Virtual {
        return .opened(remoo_sdl_attach_virtual(identity.name, identity.vendor, identity.product));
    }

    pub fn attachJoystick(identity: Identity, buttons: u16) Error!Virtual {
        const virtual: Virtual = try .opened(remoo_sdl_attach_virtual_joystick(identity.name, identity.vendor, identity.product, buttons));
        errdefer virtual.detach() catch {};
        for (0..input.max_axes) |axis| try virtual.setNumberedAxis(axis, 0);
        poll();
        return virtual;
    }

    fn opened(id: u32) Error!Virtual {
        if (id == 0) return error.Sdl;
        errdefer _ = SDL_DetachVirtualJoystick(id);
        return .{ .id = @fromBackingInt(id), .joystick = SDL_OpenJoystick(id) orelse return error.Sdl };
    }

    pub fn detach(virtual: Virtual) Error!void {
        SDL_CloseJoystick(virtual.joystick);
        if (!SDL_DetachVirtualJoystick(@backingInt(virtual.id))) return error.Sdl;
    }

    pub fn setButton(virtual: Virtual, button: Button, down: bool) Error!void {
        try virtual.setNumberedButton(@backingInt(button), down);
    }

    pub fn setAxis(virtual: Virtual, axis: Axis, value: i16) Error!void {
        try virtual.setNumberedAxis(@backingInt(axis), value);
    }

    pub fn setNumberedButton(virtual: Virtual, button: usize, down: bool) Error!void {
        if (!SDL_SetJoystickVirtualButton(virtual.joystick, @intCast(button), down)) return error.Sdl;
    }

    pub fn setNumberedAxis(virtual: Virtual, axis: usize, value: i16) Error!void {
        if (!SDL_SetJoystickVirtualAxis(virtual.joystick, @intCast(axis), value)) return error.Sdl;
    }

    pub fn setHat(virtual: Virtual, hat: usize, value: u8) Error!void {
        if (!SDL_SetJoystickVirtualHat(virtual.joystick, @intCast(hat), value)) return error.Sdl;
    }
};

fn toLog(priority: c_int, message: [*:0]const u8) callconv(.c) void {
    const warn_priority = 5;
    const text = std.mem.span(message);
    if (priority > warn_priority) log.err("SDL: {s}", .{text}) else log.warn("SDL: {s}", .{text});
}

const testing = std.testing;

pub const for_tests = struct {
    pub fn onAnotherThread(comptime body: fn () anyerror!void) !void {
        const Run = struct {
            result: anyerror!void = {},

            fn call(run: *@This()) void {
                run.result = body();
            }
        };
        var run: Run = .{};
        const thread = try std.Thread.spawn(.{}, Run.call, .{&run});
        thread.join();
        return run.result;
    }

    pub fn map(id: Id, comptime mapping: []const u8) Error!void {
        if (!SDL_SetGamepadMapping(@backingInt(id), "00000000000000000000000000000000," ++ mapping)) return error.Sdl;
    }
};

const onAnotherThread = for_tests.onAnotherThread;

fn virtualGamepadLifecycle() !void {
    try start(.virtual_only);
    defer stop();

    var found: [8]Found = undefined;
    poll();
    try testing.expectEqual(0, list(&found).len);

    const virtual: Virtual = try .attach(.{ .name = "Test Pad", .vendor = 0x1234, .product = 0x5678 });
    poll();
    try testing.expectEqualSlices(Found, &.{.{ .id = virtual.id, .kind = .gamepad }}, list(&found));

    const gamepad: Gamepad = try .open(virtual.id);
    try testing.expectEqualStrings("Test Pad", gamepad.name());
    try testing.expectEqual(0x1234, gamepad.vendor());
    try testing.expectEqual(0x5678, gamepad.product());
    try testing.expectEqual(null, gamepad.serial());
    try testing.expectEqual(State{}, gamepad.read());

    for (std.enums.values(Button)) |button| {
        try virtual.setButton(button, true);
        poll();
        try testing.expectEqual(@as(u32, 1) << @backingInt(button), gamepad.read().buttons);
        try testing.expect(gamepad.read().pressed(button));
        try virtual.setButton(button, false);
        poll();
        try testing.expect(!gamepad.read().pressed(button));
    }

    for (std.enums.values(Axis)) |axis| {
        try virtual.setAxis(axis, std.math.maxInt(i16));
        poll();
        try testing.expectEqual(std.math.maxInt(i16), gamepad.read().axis(axis));
    }

    gamepad.close();
    try virtual.detach();
    poll();
    try testing.expectEqual(0, list(&found).len);
}

test "a virtual gamepad connects, presses and disconnects on a second thread" {
    try onAnotherThread(virtualGamepadLifecycle);
}

test "SDL starts again after it stopped" {
    try onAnotherThread(virtualGamepadLifecycle);
    try onAnotherThread(virtualGamepadLifecycle);
}

fn joystickWithoutMapping() !void {
    try start(.virtual_only);
    defer stop();
    const odd: Virtual = try .attachJoystick(.{ .name = "Odd Pad", .vendor = 0x1234, .product = 0x5679 }, 40);
    const pad: Virtual = try .attach(.{ .name = "Test Pad", .vendor = 0x1234, .product = 0x5678 });
    poll();
    var found: [8]Found = undefined;
    try testing.expectEqualSlices(Found, &.{ .{ .id = pad.id, .kind = .gamepad }, .{ .id = odd.id, .kind = .joystick } }, list(&found));
    try testing.expectEqualSlices(Found, &.{.{ .id = pad.id, .kind = .gamepad }}, list(found[0..1]));
    try testing.expectEqualStrings("Odd Pad", (Found{ .id = odd.id, .kind = .joystick }).name());

    const joystick: Joystick = try .open(odd.id);
    defer joystick.close();
    try testing.expectEqualStrings("Odd Pad", joystick.name());
    try testing.expectEqual(0x1234, joystick.vendor());
    try testing.expectEqual(0x5679, joystick.product());
    try testing.expectEqual(null, joystick.serial());
    try testing.expectEqual(Joystick.Counts{ .buttons = 40, .axes = 8, .hats = 4 }, joystick.counts());
    try testing.expectEqual(Joystick.State{}, joystick.read());

    try odd.setNumberedButton(2, true);
    try odd.setNumberedButton(35, true);
    try odd.setNumberedAxis(7, -32768);
    try odd.setHat(3, 9);
    poll();
    var want: Joystick.State = .{ .buttons = 1 << 2 };
    want.axes[7] = -32768;
    want.hats[3] = 9;
    try testing.expectEqual(want, joystick.read());
}

test "a joystick without a mapping is listed after the gamepads, and read by number" {
    try onAnotherThread(joystickWithoutMapping);
}

fn mappings() !void {
    try start(.virtual_only);
    defer stop();
    try addMapping("03000000341200007856000000000000,Mapped Pad,a:b0,b:b1,");
    try testing.expectError(error.Sdl, addMapping("nonsense"));
    try testing.expect(lastError().len > 0);
}

test "a mapping is added, and a bad one is refused with a reason" {
    try onAnotherThread(mappings);
}
