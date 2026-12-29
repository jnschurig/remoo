const std = @import("std");
const testing = std.testing;
const client = @import("../control/client.zig");
const registry = @import("../control/registry.zig");
const Attached = @import("../testing/Attached.zig");
const ControlClient = @import("../testing/ControlClient.zig");
const Instances = @import("../testing/Instances.zig");
const pty = @import("../testing/pty.zig");
const wait = @import("../testing/wait.zig");
const testcore = @import("testcore_spec");
const rom = @import("test_options").testcore_rom;

const Keys = Attached.Keys;
const first_picture = Attached.first_picture;
const menu_shown = Attached.menu_shown;
const session_menu_shown = Attached.session_menu_shown;
const quiet_kitty = Attached.quiet_kitty;
const ctrl_c = "\x1b[99;5u";
const is_windows = @import("builtin").os.tag == .windows;

const Second = struct {
    in: *const Instances,
    id: *const registry.Id,
    extra: []const [:0]const u8 = quiet_kitty,
    script: []const pty.Step,
    thread: ?std.Thread = null,
    released: std.atomic.Value(bool) = .init(false),
    result: anyerror!Attached = error.NeverStarted,

    fn start(s: *Second) pty.Act {
        return .{ .ctx = s, .func = doStart };
    }

    fn hold(s: *Second) pty.Act {
        return .{ .ctx = s, .func = doHold };
    }

    fn release(s: *Second) pty.Act {
        return .{ .ctx = s, .func = doRelease };
    }

    fn waitForEnd(s: *Second) pty.Act {
        return .{ .ctx = s, .func = doWaitForEnd };
    }

    fn finish(s: *Second) !*const Attached {
        if (s.thread) |t| t.join();
        s.thread = null;
        return if (s.result) |*a| a else |err| err;
    }

    fn deinit(s: *Second) void {
        s.released.store(true, .release);
        _ = s.finish() catch return;
        if (s.result) |*a| a.deinit() else |_| {}
    }

    fn main(s: *Second) void {
        s.result = Attached.runWith(s.in, s.id, .{ .name = "second", .extra = s.extra }, s.script);
    }

    fn of(ctx: *const anyopaque) *Second {
        return @ptrCast(@alignCast(@constCast(ctx)));
    }

    fn doStart(ctx: *const anyopaque) anyerror!void {
        of(ctx).thread = try .spawn(.{}, main, .{of(ctx)});
    }

    fn doHold(ctx: *const anyopaque) anyerror!void {
        try wait.untilSet(testing.io, "the first client to let the second go on", &of(ctx).released);
    }

    fn doRelease(ctx: *const anyopaque) anyerror!void {
        of(ctx).released.store(true, .release);
    }

    fn doWaitForEnd(ctx: *const anyopaque) anyerror!void {
        of(ctx).released.store(true, .release);
        _ = try of(ctx).finish();
    }
};

const RunsOn = struct {
    in: *const Instances,
    id: *const registry.Id,

    fn act(r: *const RunsOn) pty.Act {
        return .{ .ctx = r, .func = do };
    }

    fn do(ctx: *const anyopaque) anyerror!void {
        const r: *const RunsOn = @ptrCast(@alignCast(ctx));
        try Attached.expectRunsOn(r.in, r.id);
    }
};

fn expectSignal(a: *const Attached, sig: std.posix.SIG) !void {
    if (std.posix.W.IFSIGNALED(a.r.status) and std.posix.W.TERMSIG(a.r.status) == sig) return;
    a.r.dump();
    return error.TestUnexpectedResult;
}

fn statusRowAt(a: *const Attached, shown: []const u8, buf: []u8) ![]const u8 {
    const out = a.r.out.items;
    const screen = try Attached.screenAt(out, std.mem.findLast(u8, out, shown) orelse return error.NeverShown);
    return screen.line(buf, 24);
}

test "clients: another's mode switch and panel are told, and once it is killed the one left plays on and ends the session" {
    if (is_windows) return error.SkipZigTest;
    for ([_]enum { mode, panel }{ .mode, .panel }) |by| {
        errdefer std.debug.print("by {t}\n", .{by});
        var in: Instances = try .init();
        defer in.deinit();
        defer in.killAll();
        const id = try in.start(&.{ "--playable", "--speed", "1", "--rom", rom });
        var second: Second = .{ .in = &in, .id = &id, .extra = quiet_kitty ++ .{ "--fps", "30" }, .script = undefined };
        const killed: pty.Step = .{ .bytes = "", .signal = .KILL };
        second.script = switch (by) {
            .mode => &.{
                .{ .bytes = Keys.esc, .log = first_picture },
                .{ .bytes = "", .out = "TUI", .act = second.hold() },
                killed,
            },
            .panel => &.{
                .{ .bytes = Keys.space, .log = first_picture },
                .{ .bytes = Keys.typed('c'), .out = menu_shown },
                .{ .bytes = "", .out = "CONTROLS", .act = second.hold() },
                killed,
            },
        };
        defer second.deinit();
        const runs_on: RunsOn = .{ .in = &in, .id = &id };
        var a: Attached = try .run(&in, &id, quiet_kitty, &.{
            .{ .bytes = "", .log = first_picture, .act = second.start() },
            .{ .bytes = "", .out = "2 clients" },
            .{ .bytes = "", .out = if (by == .mode) "Another client switched to TUI mode" else "Another client opened a panel", .act = second.waitForEnd() },
            .{ .bytes = if (by == .mode) Keys.typed('i') else "" },
            .{ .bytes = "", .out = "GAME", .act = runs_on.act() },
            .{ .bytes = Keys.space },
            .{ .bytes = Keys.typed('q'), .out = menu_shown },
            .{ .bytes = Keys.typed('q'), .out = session_menu_shown },
        });
        defer a.deinit();
        try a.r.expectExit(0);
        try expectSignal(try second.finish(), .KILL);
        var buf: [512]u8 = undefined;
        const row = try statusRowAt(&a, session_menu_shown, &buf);
        try testing.expect(std.mem.find(u8, row, "GAME") != null);
        try testing.expect(std.mem.find(u8, row, "clients") == null);
        try in.expectNone();
        try in.expectNoFiles();
    }
}

const Buttons = struct {
    in: *const Instances,
    want: u16,

    fn act(b: *const Buttons) pty.Act {
        return .{ .ctx = b, .func = do };
    }

    fn do(ctx: *const anyopaque) anyerror!void {
        const b: *const Buttons = @ptrCast(@alignCast(ctx));
        var l = try b.in.list();
        defer l.deinit();
        var conn: client.Conn = try .open(testing.allocator, &l.entries[0].meta, wait.default_timeout);
        defer conn.close();
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const d: wait.Deadline = .start(testing.io, "the core to see the buttons");
        while (true) : (try d.tick()) {
            const sram = (try conn.call(.read_ram, arena.allocator(), .{ .space = "save_ram", .addr = 0, .len = testcore.sram_size })).ok.data.bytes;
            if (testcore.sramButtons(sram, 0) == b.want) return;
        }
    }
};

const lr = @import("libretro");
const button_a: u16 = 1 << lr.RETRO_DEVICE_ID_JOYPAD_A;
const button_b: u16 = 1 << lr.RETRO_DEVICE_ID_JOYPAD_B;

test "clients: two hold different buttons; a killed one lets go of its own only" {
    if (is_windows) return error.SkipZigTest;
    var in: Instances = try .init();
    defer in.deinit();
    defer in.killAll();
    const id = try in.start(&.{ "--playable", "--speed", "1", "--rom", rom });
    const both: Buttons = .{ .in = &in, .want = button_a | button_b };
    const mine: Buttons = .{ .in = &in, .want = button_a };
    const none: Buttons = .{ .in = &in, .want = 0 };
    var second: Second = .{ .in = &in, .id = &id, .script = undefined };
    second.script = &.{
        .{ .bytes = Keys.typed('k'), .log = first_picture, .act = both.act() },
        .{ .bytes = "", .act = second.hold() },
        .{ .bytes = "", .signal = .KILL },
    };
    defer second.deinit();
    var a: Attached = try .run(&in, &id, quiet_kitty, &.{
        .{ .bytes = Keys.a_down, .log = first_picture, .act = second.start() },
        .{ .bytes = "", .out = "2 clients", .act = both.act() },
        .{ .bytes = "", .act = second.waitForEnd() },
        .{ .bytes = "", .act = mine.act() },
        .{ .bytes = Keys.a_up, .act = none.act() },
        .{ .bytes = Keys.space },
        .{ .bytes = Keys.typed('q'), .out = menu_shown },
        .{ .bytes = Keys.typed('d'), .out = session_menu_shown },
    });
    defer a.deinit();
    try a.expectEnd(0, "it keeps running");
    try expectSignal(try second.finish(), .KILL);
    try Attached.expectRunsOn(&in, &id);
}

test "clients: however one leaves another, the count follows and the session plays on" {
    if (is_windows) return error.SkipZigTest;
    var in: Instances = try .init();
    defer in.deinit();
    defer in.killAll();
    const id = try in.start(&.{ "--playable", "--speed", "1", "--rom", rom });
    const socket = try in.waitForOne();
    defer testing.allocator.free(socket);
    var other: ControlClient = try .remote(socket);
    defer other.close();
    other.statuses = true;
    try other.send("{\"id\":1,\"cmd\":\"join\"}\n");
    const Way = struct { name: []const u8, script: []const pty.Step };
    const ways = [_]Way{
        .{ .name = "q q", .script = &Attached.sessionMenuThen(Keys.typed('q')) },
        .{ .name = "q d", .script = &Attached.sessionMenuThen(Keys.typed('d')) },
        .{ .name = "Ctrl-C twice", .script = &.{ .{ .bytes = ctrl_c, .log = first_picture }, .{ .bytes = ctrl_c, .out = "Press Ctrl-C again to quit" } } },
        .{ .name = "SIGTERM", .script = &.{.{ .bytes = "", .log = first_picture, .signal = .TERM }} },
        .{ .name = "closed window", .script = &.{.{ .bytes = "", .log = first_picture, .hangup = .with_sighup }} },
        .{ .name = "closed window, no SIGHUP", .script = &.{.{ .bytes = "", .log = first_picture, .hangup = .without_sighup }} },
        .{ .name = "SIGKILL", .script = &.{.{ .bytes = "", .log = first_picture, .signal = .KILL }} },
    };
    for (ways) |way| {
        errdefer std.debug.print("leaving by {s}\n", .{way.name});
        var a: Attached = try .run(&in, &id, quiet_kitty, way.script);
        defer a.deinit();
        try waitForCount(&other, 2);
        try waitForCount(&other, 1);
        try Attached.expectRunsOn(&in, &id);
    }
    try other.send("{\"id\":2,\"cmd\":\"leave\",\"end\":true}\n");
    while (try other.line()) |_| {}
    try in.waitForNone();
    try in.waitForNoFiles();
}

fn waitForCount(c: *ControlClient, n: u32) !void {
    var want: [32]u8 = undefined;
    const part = try std.mem.print(&want, "\"clients\":{d},\"panel", .{n});
    const d: wait.Deadline = .start(testing.io, part);
    while (try c.line()) |l| {
        if (std.mem.find(u8, l, part) != null) return;
        if (d.expired()) return error.TestTimeout;
    }
    return error.Disconnected;
}

test "clients: two that quit together end the session" {
    if (is_windows) return error.SkipZigTest;
    var in: Instances = try .init();
    defer in.deinit();
    defer in.killAll();
    const id = try in.start(&.{ "--playable", "--speed", "1", "--rom", rom });
    var second: Second = .{ .in = &in, .id = &id, .script = undefined };
    const asked: pty.Step = .{ .bytes = ctrl_c, .out = "Press Ctrl-C again to quit" };
    second.script = &.{ .{ .bytes = "", .log = first_picture, .act = second.hold() }, .{ .bytes = ctrl_c }, asked };
    defer second.deinit();
    var a: Attached = try .run(&in, &id, quiet_kitty, &.{
        .{ .bytes = "", .log = first_picture, .act = second.start() },
        .{ .bytes = ctrl_c, .out = "2 clients", .act = second.release() },
        asked,
    });
    defer a.deinit();
    try a.r.expectExit(0);
    try (try second.finish()).r.expectExit(0);
    try in.waitForNone();
    try in.waitForNoFiles();
}

test "clients: ending a session for everyone asks first, and closes the other's view of it" {
    if (is_windows) return error.SkipZigTest;
    var in: Instances = try .init();
    defer in.deinit();
    defer in.killAll();
    const id = try in.start(&.{ "--playable", "--speed", "1", "--rom", rom });
    var second: Second = .{ .in = &in, .id = &id, .script = &.{.{ .bytes = "", .log = first_picture }} };
    defer second.deinit();
    var a: Attached = try .run(&in, &id, quiet_kitty, &.{
        .{ .bytes = "", .log = first_picture, .act = second.start() },
        .{ .bytes = Keys.space, .out = "2 clients" },
        .{ .bytes = Keys.typed('q'), .out = menu_shown },
        .{ .bytes = Keys.typed('x'), .out = session_menu_shown },
        .{ .bytes = "\x1b[13u", .out = "1 other client shows this session" },
    });
    defer a.deinit();
    try a.r.expectExit(0);
    try (try second.finish()).expectEnd(0, ": it was killed");
    try in.waitForNone();
    try in.waitForNoFiles();
}

test "clients: one whose terminal reports no key releases stays in TUI mode and leaves the others alone" {
    if (is_windows) return error.SkipZigTest;
    var in: Instances = try .init();
    defer in.deinit();
    defer in.killAll();
    const id = try in.start(&.{ "--playable", "--speed", "1", "--rom", rom });
    var second: Second = .{ .in = &in, .id = &id, .extra = &.{"--no-audio"}, .script = undefined };
    second.script = &.{
        .{ .bytes = "", .log = first_picture, .act = second.hold() },
        .{ .bytes = " " },
        .{ .bytes = "q", .out = menu_shown },
        .{ .bytes = "d", .out = session_menu_shown },
    };
    defer second.deinit();
    const runs_on: RunsOn = .{ .in = &in, .id = &id };
    var a: Attached = try .run(&in, &id, quiet_kitty, &.{
        .{ .bytes = "", .log = first_picture, .act = second.start() },
        .{ .bytes = "", .out = "2 clients", .act = runs_on.act() },
        .{ .bytes = Keys.esc, .act = second.waitForEnd() },
        .{ .bytes = Keys.typed('i'), .out = "TUI" },
        .{ .bytes = Keys.space, .out = "GAME" },
        .{ .bytes = Keys.typed('q'), .out = menu_shown },
        .{ .bytes = Keys.typed('q'), .out = session_menu_shown },
    });
    defer a.deinit();
    try a.r.expectExit(0);
    const left = try second.finish();
    try left.expectEnd(0, "it keeps running");
    try testing.expect(std.mem.find(u8, left.r.out.items, " GAME ") == null);
    try testing.expect(std.mem.find(u8, a.r.out.items, "Another client") == null);
    try in.expectNone();
}
