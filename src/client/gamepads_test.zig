const std = @import("std");
const Io = std.Io;
const testing = std.testing;
const Reader = @import("../gamepad/Reader.zig");
const Attached = @import("../testing/Attached.zig");
const HeldButtons = @import("../testing/HeldButtons.zig");
const Instances = @import("../testing/Instances.zig");
const pty = @import("../testing/pty.zig");
const rom = @import("test_options").testcore_rom;

const Keys = Attached.Keys;
const is_windows = @import("builtin").os.tag == .windows;
const active = "debug(gamepad): active: new presses count from now on";
const inactive = "debug(gamepad): inactive: inputs are released";
const quiet = Attached.quiet_kitty ++ [_][:0]const u8{"--verbose"};
const focus_in = "\x1b[I";
const focus_out = "\x1b[O";

extern "c" fn mkfifo(path: [*:0]const u8, mode: std.c.mode_t) c_int;

const Pads = struct {
    in: *const Instances,
    env: [:0]u8,
    file: Io.File,

    fn init(in: *const Instances) !Pads {
        const env = try testing.allocator.printSentinel(Reader.Source.env_name ++ "={s}/pads", .{Io.Dir.path.dirname(in.path).?}, 0);
        errdefer testing.allocator.free(env);
        const path = env[Reader.Source.env_name.len + 1 ..];
        try testing.expectEqual(0, mkfifo(path, 0o600));
        return .{ .in = in, .env = env, .file = try Io.Dir.cwd().openFile(testing.io, path, .{ .mode = .read_write }) };
    }

    fn deinit(p: *const Pads) void {
        p.file.close(testing.io);
        testing.allocator.free(p.env);
    }

    fn attach(p: *const Pads, extra: []const [:0]const u8, script: []const pty.Step) !Attached {
        const id = try p.in.start(&.{ "--playable", "--speed", "1", "--rom", rom, "--verbose" });
        return .runWith(p.in, &id, .{ .extra = extra, .env = &.{p.env} }, script);
    }
};

const Do = struct {
    pads: *const Pads,
    lines: []const u8,
    held: ?u16 = null,

    fn act(d: *const Do) pty.Act {
        return .{ .ctx = d, .func = do };
    }

    fn do(ctx: *const anyopaque) anyerror!void {
        const d: *const Do = @ptrCast(@alignCast(ctx));
        try d.pads.file.writeStreamingAll(testing.io, d.lines);
        if (d.held) |want| try (HeldButtons{ .in = d.pads.in, .want = want }).untilSeen();
    }
};

const then_quit = [_]pty.Step{
    .{ .bytes = Keys.space },
    .{ .bytes = Keys.typed('q'), .out = Attached.menu_shown },
    .{ .bytes = Keys.typed('q'), .out = Attached.session_menu_shown },
};

test "gamepads: play, disconnect with a button held, reconnect, and lose and regain the focus, also behind a panel" {
    if (is_windows) return error.SkipZigTest;
    var in: Instances = try .init();
    defer in.deinit();
    defer in.killAll();
    const pads: Pads = try .init(&in);
    defer pads.deinit();
    const connect: Do = .{ .pads = &pads, .lines = "connect 1\n" };
    const south: Do = .{ .pads = &pads, .lines = "press 1 south\n", .held = HeldButtons.b };
    const disconnect: Do = .{ .pads = &pads, .lines = "disconnect 1\n", .held = 0 };
    const east: Do = .{ .pads = &pads, .lines = "press 1 east\n", .held = HeldButtons.a };
    const none: HeldButtons = .{ .in = &in, .want = 0 };
    const west: Do = .{ .pads = &pads, .lines = "press 1 west\n", .held = HeldButtons.y };
    var a = try pads.attach(quiet, &([_]pty.Step{
        .{ .bytes = "", .log = active, .act = connect.act() },
        .{ .bytes = "", .out = "Test Pad 1: controller 1", .act = south.act() },
        .{ .bytes = "", .act = disconnect.act() },
        .{ .bytes = "", .out = "Test Pad 1 disconnected (controller 1)", .act = connect.act() },
        .{ .bytes = "", .out = "Test Pad 1: controller 1", .act = east.act() },
        .{ .bytes = focus_out, .act = none.act() },
        .{ .bytes = focus_in, .log = inactive },
        .{ .bytes = "", .log = active, .act = west.act() },
        .{ .bytes = Keys.space },
        .{ .bytes = Keys.typed('c'), .out = Attached.menu_shown },
        .{ .bytes = "", .log = active },
        .{ .bytes = focus_out },
        .{ .bytes = Keys.space, .log = inactive },
        .{ .bytes = focus_in, .log = "controls closed" },
        .{ .bytes = "", .log = active },
    } ++ then_quit));
    defer a.deinit();
    try a.r.expectExit(0);
    try pty.expectCount(a.r.log_text, "debug(gamepad): SDL started", 1);
    try in.waitForNone();
    const session_log = try in.readLog();
    defer testing.allocator.free(session_log);
    try pty.expectContains(session_log, "remoo test core: port 0 buttons 0x");
    try pty.expectCount(session_log, "(gamepad)", 0);
}

test "gamepads: a button bound to mode switches it, and background input acts without the focus" {
    if (is_windows) return error.SkipZigTest;
    var in: Instances = try .init();
    defer in.deinit();
    defer in.killAll();
    const pads: Pads = try .init(&in);
    defer pads.deinit();
    try in.tmp.dir.writeFile(testing.io, .{ .sub_path = "config.lua", .data = "return { controls = { global = { pad = { mode = 'r3' } } }, input = { gamepad = { accept_background_input = true } } }\n" });
    const config = try testing.allocator.printSentinel("{s}/config.lua", .{Io.Dir.path.dirname(in.path).?}, 0);
    defer testing.allocator.free(config);
    const connect: Do = .{ .pads = &pads, .lines = "connect 1\n" };
    const mode: Do = .{ .pads = &pads, .lines = "press 1 r3\nrelease 1 r3\n" };
    const south: Do = .{ .pads = &pads, .lines = "press 1 south\n", .held = HeldButtons.b };
    var a = try pads.attach(quiet ++ [_][:0]const u8{ "--config", config }, &([_]pty.Step{
        .{ .bytes = focus_out, .log = active, .act = connect.act() },
        .{ .bytes = "", .out = "Test Pad 1: controller 1", .act = mode.act() },
        .{ .bytes = "", .out = "TUI", .act = mode.act() },
        .{ .bytes = "", .out = "GAME", .act = south.act() },
    } ++ then_quit));
    defer a.deinit();
    try a.r.expectExit(0);
}

test "gamepads: turned off, SDL never starts" {
    if (is_windows) return error.SkipZigTest;
    var in: Instances = try .init();
    defer in.deinit();
    defer in.killAll();
    const pads: Pads = try .init(&in);
    defer pads.deinit();
    var a = try pads.attach(quiet ++ [_][:0]const u8{"--input.gamepad.enabled=false"}, &([_]pty.Step{
        .{ .bytes = "", .log = Attached.first_picture },
    } ++ then_quit));
    defer a.deinit();
    try a.r.expectExit(0);
    try pty.expectCount(a.r.log_text, "(gamepad)", 1);
    try pty.expectContains(a.r.log_text, "info(gamepad): off (input.gamepad.enabled)");
}

test "gamepads: a game button is remapped in the controls screen, plays, and is still there after a restart" {
    if (is_windows) return error.SkipZigTest;
    var in: Instances = try .init();
    defer in.deinit();
    defer in.killAll();
    const pads: Pads = try .init(&in);
    defer pads.deinit();
    try in.tmp.dir.writeFile(testing.io, .{ .sub_path = "config.lua", .data = "return { controls = require 'controls' }\n" });
    const config = try testing.allocator.printSentinel("{s}/config.lua", .{Io.Dir.path.dirname(in.path).?}, 0);
    defer testing.allocator.free(config);
    const args = quiet ++ [_][:0]const u8{ "--config", config };
    const connect: Do = .{ .pads = &pads, .lines = "connect 1\n" };
    const bind: Do = .{ .pads = &pads, .lines = "press 1 r3\nrelease 1 r3\n" };
    const play: Do = .{ .pads = &pads, .lines = "press 1 r3\n", .held = HeldButtons.a };
    const release: Do = .{ .pads = &pads, .lines = "release 1 r3\ndisconnect 1\n", .held = 0 };
    {
        var a = try pads.attach(args, &([_]pty.Step{
            .{ .bytes = "", .log = active, .act = connect.act() },
            .{ .bytes = Keys.space, .out = "Test Pad 1: controller 1" },
            .{ .bytes = Keys.typed('c'), .out = Attached.menu_shown },
            .{ .bytes = comptime Keys.typed('j') ++ Keys.typed('j') ++ Keys.typed('j') ++ Keys.typed('j') ++ "\x1b[13u", .log = active },
            .{ .bytes = "", .out = "for controller 1 A", .act = bind.act() },
            .{ .bytes = Keys.space, .log = "info(controls): retropad: controller 1 a bound to gamepad r3" },
            .{ .bytes = "", .log = "controls closed", .act = play.act() },
            .{ .bytes = "", .act = release.act() },
        } ++ then_quit));
        defer a.deinit();
        try a.r.expectExit(0);
        try in.waitForNone();
    }
    var a = try pads.attach(args, &([_]pty.Step{
        .{ .bytes = "", .log = active, .act = connect.act() },
        .{ .bytes = "", .out = "Test Pad 1: controller 1", .act = play.act() },
    } ++ then_quit));
    defer a.deinit();
    try a.r.expectExit(0);
}
