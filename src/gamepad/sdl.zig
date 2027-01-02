const std = @import("std");
const Labels = @import("labels.zig").Labels;

const log = std.log.scoped(.gamepad);

const Handle = opaque {};
const Joystick = opaque {};

const LogFn = *const fn (priority: c_int, message: [*:0]const u8) callconv(.c) void;

extern fn remoo_sdl_start(log_fn: LogFn, hardware: bool) callconv(.c) bool;
extern fn remoo_sdl_poll() callconv(.c) void;
extern fn remoo_sdl_read(gamepad: *Handle, state: *State) callconv(.c) void;
extern fn remoo_sdl_describe(gamepad: *Handle, description: *Description) callconv(.c) void;
extern fn remoo_sdl_attach_virtual(name: [*:0]const u8, vendor: u16, product: u16) callconv(.c) u32;

extern fn SDL_Quit() callconv(.c) void;
extern fn SDL_GetError() callconv(.c) [*:0]const u8;
extern fn SDL_GetPlatform() callconv(.c) [*:0]const u8;
extern fn SDL_LockJoysticks() callconv(.c) void;
extern fn SDL_UnlockJoysticks() callconv(.c) void;
extern fn SDL_DelayNS(ns: u64) callconv(.c) void;
extern fn SDL_free(memory: ?*anyopaque) callconv(.c) void;
extern fn SDL_GetGamepads(count: *c_int) callconv(.c) ?[*]u32;
extern fn SDL_OpenGamepad(id: u32) callconv(.c) ?*Handle;
extern fn SDL_CloseGamepad(gamepad: *Handle) callconv(.c) void;
extern fn SDL_GetGamepadNameForID(id: u32) callconv(.c) ?[*:0]const u8;
extern fn SDL_GetGamepadName(gamepad: *Handle) callconv(.c) ?[*:0]const u8;
extern fn SDL_GetGamepadSerial(gamepad: *Handle) callconv(.c) ?[*:0]const u8;
extern fn SDL_GetGamepadVendor(gamepad: *Handle) callconv(.c) u16;
extern fn SDL_GetGamepadProduct(gamepad: *Handle) callconv(.c) u16;
extern fn SDL_AddGamepadMapping(mapping: [*:0]const u8) callconv(.c) c_int;
extern fn SDL_SetGamepadMapping(id: u32, mapping: [*:0]const u8) callconv(.c) bool;
extern fn SDL_IsJoystickVirtual(id: u32) callconv(.c) bool;
extern fn SDL_GetGamepadJoystick(gamepad: *Handle) callconv(.c) ?*Joystick;
extern fn SDL_GetJoystickName(joystick: *Joystick) callconv(.c) ?[*:0]const u8;
extern fn SDL_OpenJoystick(id: u32) callconv(.c) ?*Joystick;
extern fn SDL_CloseJoystick(joystick: *Joystick) callconv(.c) void;
extern fn SDL_SetJoystickVirtualButton(joystick: *Joystick, button: c_int, down: bool) callconv(.c) bool;
extern fn SDL_SetJoystickVirtualAxis(joystick: *Joystick, axis: c_int, value: i16) callconv(.c) bool;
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

pub fn list(buffer: []Id) []Id {
    var count: c_int = 0;
    const ids = SDL_GetGamepads(&count) orelse return buffer[0..0];
    defer SDL_free(ids);
    var kept: usize = 0;
    for (ids[0..@intCast(count)]) |id| {
        if (kept == buffer.len) break;
        if (hardware == .virtual_only and !SDL_IsJoystickVirtual(id)) continue;
        buffer[kept] = @fromBackingInt(id);
        kept += 1;
    }
    return buffer[0..kept];
}

pub fn nameOf(id: Id) []const u8 {
    return std.mem.span(SDL_GetGamepadNameForID(@backingInt(id)) orelse return "gamepad");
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

pub const Virtual = struct {
    id: Id,
    joystick: *Joystick,

    pub const Identity = struct {
        name: [:0]const u8 = "Virtual Gamepad",
        vendor: u16 = 0,
        product: u16 = 0,
    };

    pub fn attach(identity: Identity) Error!Virtual {
        const id = remoo_sdl_attach_virtual(identity.name, identity.vendor, identity.product);
        if (id == 0) return error.Sdl;
        errdefer _ = SDL_DetachVirtualJoystick(id);
        return .{ .id = @fromBackingInt(id), .joystick = SDL_OpenJoystick(id) orelse return error.Sdl };
    }

    pub fn detach(virtual: Virtual) Error!void {
        SDL_CloseJoystick(virtual.joystick);
        if (!SDL_DetachVirtualJoystick(@backingInt(virtual.id))) return error.Sdl;
    }

    pub fn setButton(virtual: Virtual, button: Button, down: bool) Error!void {
        if (!SDL_SetJoystickVirtualButton(virtual.joystick, @backingInt(button), down)) return error.Sdl;
    }

    pub fn setAxis(virtual: Virtual, axis: Axis, value: i16) Error!void {
        if (!SDL_SetJoystickVirtualAxis(virtual.joystick, @backingInt(axis), value)) return error.Sdl;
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

    var ids: [8]Id = undefined;
    poll();
    try testing.expectEqual(0, list(&ids).len);

    const virtual: Virtual = try .attach(.{ .name = "Test Pad", .vendor = 0x1234, .product = 0x5678 });
    poll();
    try testing.expectEqualSlices(Id, &.{virtual.id}, list(&ids));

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
    try testing.expectEqual(0, list(&ids).len);
}

test "a virtual gamepad connects, presses and disconnects on a second thread" {
    try onAnotherThread(virtualGamepadLifecycle);
}

test "SDL starts again after it stopped" {
    try onAnotherThread(virtualGamepadLifecycle);
    try onAnotherThread(virtualGamepadLifecycle);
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
