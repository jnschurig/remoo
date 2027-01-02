const std = @import("std");
const Io = std.Io;
const testing = std.testing;
const Attached = @import("../testing/Attached.zig");
const HeldButtons = @import("../testing/HeldButtons.zig");
const Instances = @import("../testing/Instances.zig");
const TestPads = @import("../testing/TestPads.zig");
const pad_layout = @import("../testing/pad_layout.zig");
const pty = @import("../testing/pty.zig");
const rom = @import("test_options").testcore_rom;

const Keys = Attached.Keys;
const is_windows = @import("builtin").os.tag == .windows;
const active = "debug(gamepad): active: new presses count from now on";
const inactive = "debug(gamepad): inactive: inputs are released";
const quiet = Attached.quiet_kitty ++ [_][:0]const u8{"--verbose"};
const controllers = "{ { pad = " ++ pad_layout.lua ++ " } }";
const focus_in = "\x1b[I";
const focus_out = "\x1b[O";

fn attach(p: *const TestPads, extra: []const [:0]const u8, script: []const pty.Step) !Attached {
    const id = try p.in.startSaving(&.{ "--playable", "--speed", "1", "--rom", rom, "--verbose" });
    for (extra) |x| {
        if (std.mem.eql(u8, x, "--config")) return .runWith(p.in, &id, .{ .extra = extra, .env = &.{p.env} }, script);
    }
    try p.in.tmp.dir.writeFile(testing.io, .{ .sub_path = "pads.lua", .data = "return { controls = { retropad = " ++ controllers ++ " } }\n" });
    const config = try testing.allocator.printSentinel("{s}/pads.lua", .{Io.Dir.path.dirname(p.in.path).?}, 0);
    defer testing.allocator.free(config);
    const with_pads = try std.mem.concat(testing.allocator, [:0]const u8, &.{ extra, &.{ "--config", config } });
    defer testing.allocator.free(with_pads);
    return .runWith(p.in, &id, .{ .extra = with_pads, .env = &.{p.env} }, script);
}

const Do = struct {
    pads: *const TestPads,
    lines: []const u8,
    held: ?u16 = null,

    fn act(d: *const Do) pty.Act {
        return .{ .ctx = d, .func = do };
    }

    fn do(ctx: *const anyopaque) anyerror!void {
        const d: *const Do = @ptrCast(@alignCast(ctx));
        try d.pads.write(d.lines);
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
    const pads: TestPads = try .init(&in);
    defer pads.deinit();
    const connect: Do = .{ .pads = &pads, .lines = "connect 1\n" };
    const south: Do = .{ .pads = &pads, .lines = "press 1 south\n", .held = HeldButtons.b };
    const disconnect: Do = .{ .pads = &pads, .lines = "disconnect 1\n", .held = 0 };
    const east: Do = .{ .pads = &pads, .lines = "press 1 east\n", .held = HeldButtons.a };
    const none: HeldButtons = .{ .in = &in, .want = 0 };
    const west: Do = .{ .pads = &pads, .lines = "press 1 west\n", .held = HeldButtons.y };
    var a = try attach(&pads, quiet, &([_]pty.Step{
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
    const pads: TestPads = try .init(&in);
    defer pads.deinit();
    try in.tmp.dir.writeFile(testing.io, .{ .sub_path = "config.lua", .data = "return { controls = { retropad = " ++ controllers ++ ", global = { pad = { mode = 'r3' } } }, input = { gamepad = { accept_background_input = true } } }\n" });
    const config = try testing.allocator.printSentinel("{s}/config.lua", .{Io.Dir.path.dirname(in.path).?}, 0);
    defer testing.allocator.free(config);
    const connect: Do = .{ .pads = &pads, .lines = "connect 1\n" };
    const mode: Do = .{ .pads = &pads, .lines = "press 1 r3\nrelease 1 r3\n" };
    const south: Do = .{ .pads = &pads, .lines = "press 1 south\n", .held = HeldButtons.b };
    var a = try attach(&pads, quiet ++ [_][:0]const u8{ "--config", config }, &([_]pty.Step{
        .{ .bytes = focus_out, .log = active, .act = connect.act() },
        .{ .bytes = "", .out = "Test Pad 1: controller 1", .act = mode.act() },
        .{ .bytes = "", .out = "TUI", .act = mode.act() },
        .{ .bytes = "", .out = "GAME", .act = south.act() },
    } ++ then_quit));
    defer a.deinit();
    try a.r.expectExit(0);
}

const no_releases: []const [:0]const u8 = &.{ "--no-audio", "--verbose" };
const then_quit_plain = [_]pty.Step{
    .{ .bytes = " " },
    .{ .bytes = "q", .out = Attached.menu_shown },
    .{ .bytes = "q", .out = Attached.session_menu_shown },
};

test "gamepads: without key releases, one connected before the start plays at once, and its loss disables game mode once it is left" {
    if (is_windows) return error.SkipZigTest;
    var in: Instances = try .init();
    defer in.deinit();
    defer in.killAll();
    const pads: TestPads = try .init(&in);
    defer pads.deinit();
    try pads.write("connect 1\n");
    const south: Do = .{ .pads = &pads, .lines = "press 1 south\n", .held = HeldButtons.b };
    const disconnect: Do = .{ .pads = &pads, .lines = "disconnect 1\n", .held = 0 };
    var a = try attach(&pads, no_releases, &([_]pty.Step{
        .{ .bytes = "", .log = active, .act = south.act() },
        .{ .bytes = "", .out = "GAMEPAD ONLY", .act = disconnect.act() },
        .{ .bytes = "\x1d", .out = "Test Pad 1 disconnected (controller 1)" },
        .{ .bytes = "p", .out = "GAME MODE DISABLED" },
        .{ .bytes = "", .log = "debug(input): action: toggle_pause" },
    } ++ then_quit_plain));
    defer a.deinit();
    try a.r.expectExit(0);
    try pty.expectContains(a.r.log_text, "info(input): a gamepad is connected: game mode enabled");
    try pty.expectContains(a.r.log_text, "info(input): mode: game, since a gamepad was found at the start");
}

test "gamepads: without key releases, one connected later only enables game mode" {
    if (is_windows) return error.SkipZigTest;
    var in: Instances = try .init();
    defer in.deinit();
    defer in.killAll();
    const pads: TestPads = try .init(&in);
    defer pads.deinit();
    const connect: Do = .{ .pads = &pads, .lines = "connect 1\n" };
    const south: Do = .{ .pads = &pads, .lines = "press 1 south\n", .held = HeldButtons.b };
    var a = try attach(&pads, no_releases, &([_]pty.Step{
        .{ .bytes = "", .log = active, .act = connect.act() },
        .{ .bytes = "i", .out = "TUI  GAMEPAD ONLY" },
        .{ .bytes = "", .out = "GAME  GAMEPAD ONLY", .act = south.act() },
    } ++ then_quit_plain));
    defer a.deinit();
    try a.r.expectExit(0);
    try pty.expectCount(a.r.log_text, "since a gamepad was found at the start", 0);
}

test "gamepads: bad lines in gamecontrollerdb.txt are told" {
    if (is_windows) return error.SkipZigTest;
    var in: Instances = try .init();
    defer in.deinit();
    defer in.killAll();
    const pads: TestPads = try .init(&in);
    defer pads.deinit();
    try in.tmp.dir.writeFile(testing.io, .{ .sub_path = "config.lua", .data = "return {}\n" });
    try in.tmp.dir.writeFile(testing.io, .{ .sub_path = "gamecontrollerdb.txt", .data = "nonsense\n" });
    const config = try testing.allocator.printSentinel("{s}/config.lua", .{Io.Dir.path.dirname(in.path).?}, 0);
    defer testing.allocator.free(config);
    var a = try attach(&pads, quiet ++ [_][:0]const u8{ "--config", config }, &([_]pty.Step{
        .{ .bytes = "", .out = "gamecontrollerdb.txt: 1 bad line" },
        .{ .bytes = "", .log = Attached.first_picture },
    } ++ then_quit));
    defer a.deinit();
    try a.r.expectExit(0);
    try pty.expectCount(a.r.log_text, "warning(messages): gamecontrollerdb.txt: 1 bad line", 1);
}

test "gamepads: turned off, SDL never starts" {
    if (is_windows) return error.SkipZigTest;
    var in: Instances = try .init();
    defer in.deinit();
    defer in.killAll();
    const pads: TestPads = try .init(&in);
    defer pads.deinit();
    var a = try attach(&pads, quiet ++ [_][:0]const u8{"--input.gamepad.enabled=false"}, &([_]pty.Step{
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
    const pads: TestPads = try .init(&in);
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
        var a = try attach(&pads, args, &([_]pty.Step{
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
    var a = try attach(&pads, args, &([_]pty.Step{
        .{ .bytes = "", .log = active, .act = connect.act() },
        .{ .bytes = "", .out = "Test Pad 1: controller 1", .act = play.act() },
    } ++ then_quit));
    defer a.deinit();
    try a.r.expectExit(0);
}

test "gamepads: a joystick without a layout is bound by number, plays, and does so again after a restart" {
    if (is_windows) return error.SkipZigTest;
    var in: Instances = try .init();
    defer in.deinit();
    defer in.killAll();
    const pads: TestPads = try .init(&in);
    defer pads.deinit();
    try in.tmp.dir.writeFile(testing.io, .{ .sub_path = "config.lua", .data = "return { controls = require 'controls' }\n" });
    const config = try testing.allocator.printSentinel("{s}/config.lua", .{Io.Dir.path.dirname(in.path).?}, 0);
    defer testing.allocator.free(config);
    const args = quiet ++ [_][:0]const u8{ "--config", config };
    const connect: Do = .{ .pads = &pads, .lines = "joystick 1 Odd Pad\npress 1 j01\nrelease 1 j01\n" };
    const bind: Do = .{ .pads = &pads, .lines = "press 1 j03\nrelease 1 j03\n" };
    const play: Do = .{ .pads = &pads, .lines = "press 1 j03\n", .held = HeldButtons.a };
    const first_press: Do = .{ .pads = &pads, .lines = "joystick 1 Odd Pad\npress 1 j03\n", .held = HeldButtons.a };
    const release: Do = .{ .pads = &pads, .lines = "release 1 j03\ndisconnect 1\n", .held = 0 };
    {
        var a = try attach(&pads, args, &([_]pty.Step{
            .{ .bytes = "", .log = active, .act = connect.act() },
            .{ .bytes = Keys.space, .out = "Odd Pad: controller 1" },
            .{ .bytes = Keys.typed('c'), .out = Attached.menu_shown },
            .{ .bytes = comptime Keys.typed('j') ++ Keys.typed('j') ++ Keys.typed('j') ++ Keys.typed('j') ++ "\x1b[13u", .log = active },
            .{ .bytes = "", .out = "for controller 1 A", .act = bind.act() },
            .{ .bytes = Keys.space, .log = "info(controls): retropad: controller 1 a bound to gamepad j03" },
            .{ .bytes = "", .log = "controls closed", .act = play.act() },
            .{ .bytes = "", .act = release.act() },
            .{ .bytes = "", .out = "Odd Pad disconnected (controller 1)", .act = first_press.act() },
            .{ .bytes = "", .act = release.act() },
        } ++ then_quit));
        defer a.deinit();
        try a.r.expectExit(0);
        try in.waitForNone();
    }
    var a = try attach(&pads, args, &([_]pty.Step{
        .{ .bytes = "", .log = active, .act = first_press.act() },
        .{ .bytes = "", .out = "Odd Pad: controller 1" },
    } ++ then_quit));
    defer a.deinit();
    try a.r.expectExit(0);
}
