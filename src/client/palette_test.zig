const std = @import("std");
const Io = std.Io;
const testing = std.testing;
const registry = @import("../control/registry.zig");
const Attached = @import("../testing/Attached.zig");
const ControlClient = @import("../testing/ControlClient.zig");
const Instances = @import("../testing/Instances.zig");
const pty = @import("../testing/pty.zig");
const wait = @import("../testing/wait.zig");
const test_options = @import("test_options");
const testcore = @import("testcore_spec");
const rom = test_options.testcore_rom;

const Keys = Attached.Keys;
const first_picture = Attached.first_picture;
const is_windows = @import("builtin").os.tag == .windows;
const enter = "\x1b[13u";
const ctrl_c = "\x1b[99;5u";
const quit_asked = "Press Ctrl-C again to quit";

fn text(comptime s: []const u8) []const u8 {
    comptime var keys: []const u8 = "";
    inline for (s) |c| keys = keys ++ comptime Keys.typed(c);
    return keys;
}

fn line(comptime s: []const u8) []const u8 {
    return comptime text(":" ++ s) ++ enter;
}

fn overGame(comptime s: []const u8) []const u8 {
    return comptime Keys.space ++ line(s);
}

fn typing(s: []const u8) ![]u8 {
    const gpa = testing.allocator;
    var keys: std.ArrayList(u8) = .empty;
    errdefer keys.deinit(gpa);
    for (s) |c| try keys.print(gpa, "\x1b[{d}u", .{c});
    try keys.appendSlice(gpa, enter);
    return keys.toOwnedSlice(gpa);
}

const Bare = struct {
    in: Instances,

    fn run(b: *const Bare, script: []const pty.Step) !pty.Run {
        return b.runWith(&.{}, script);
    }

    fn runWith(b: *const Bare, first: []const [:0]const u8, script: []const pty.Step) !pty.Run {
        const gpa = testing.allocator;
        const root = std.Io.Dir.path.dirname(b.in.path).?;
        const log_path = try gpa.printSentinel("{s}/bare.log", .{root}, 0);
        defer gpa.free(log_path);
        const cwd = try gpa.dupeSentinel(u8, root, 0);
        defer gpa.free(cwd);
        var env: [4][:0]const u8 = undefined;
        var n: usize = 0;
        defer for (env[0..n]) |e| gpa.free(e);
        for ([_][]const u8{ "HOME", "XDG_STATE_HOME", "XDG_CONFIG_HOME" }) |name| {
            env[n] = try gpa.printSentinel("{s}={s}", .{ name, root }, 0);
            n += 1;
        }
        env[n] = try gpa.printSentinel("REMOO_RUNTIME_DIR={s}", .{b.in.path}, 0);
        n += 1;
        const args = try std.mem.concat(gpa, [:0]const u8, &.{ first, &.{ "--renderer", "ascii", "--no-audio", "--no-config", "--keyboard", "kitty", "--log-file", log_path } });
        defer gpa.free(args);
        return pty.runRemoo(gpa, .{ .args = args, .log_path = log_path, .env = &env, .cwd = cwd }, script);
    }
};

const Game = struct {
    rom: [:0]u8,
    core: [:0]u8,

    fn init() !Game {
        const cwd = Io.Dir.cwd();
        const game = try cwd.realPathFileAlloc(testing.io, rom, testing.allocator);
        errdefer testing.allocator.free(game);
        return .{ .rom = game, .core = try cwd.realPathFileAlloc(testing.io, test_options.test_core_path, testing.allocator) };
    }

    fn deinit(g: *const Game) void {
        testing.allocator.free(g.rom);
        testing.allocator.free(g.core);
    }

    fn typeSpawn(g: *const Game, options: []const u8) ![]u8 {
        const typed = try testing.allocator.print(":spawn {s} --core '{s}' --rom '{s}'", .{ options, g.core, g.rom });
        defer testing.allocator.free(typed);
        return typing(typed);
    }
};

fn after(log_text: []const u8, comptime mark: []const u8) ![]const u8 {
    try pty.expectContains(log_text, mark);
    const rest = log_text[std.mem.find(u8, log_text, mark).? + mark.len ..];
    return rest[0 .. std.mem.findScalar(u8, rest, '\n') orelse rest.len];
}

const succeeded = " succeeded: ";

test "palette: attach, detach and kill in bare remoo, also from the message view, which closes" {
    if (is_windows) return error.SkipZigTest;
    var b: Bare = .{ .in = try .init() };
    defer b.in.deinit();
    defer b.in.killAll();
    _ = try b.in.start(&.{ "--playable", "--speed", "1", "--rom", rom, "--name", "bot" });
    var r = try b.run(&.{
        .{ .bytes = line("messages"), .out = "o: open ROM" },
        .{ .bytes = line("attach @bot"), .log = "messages opened" },
        .{ .bytes = overGame("detach"), .log = first_picture },
        .{ .bytes = line("attach @bot"), .out = "Detached from testcore (session " },
        .{ .bytes = overGame("kill"), .log = first_picture },
        .{ .bytes = ctrl_c, .out = "Ended testcore (session " },
        .{ .bytes = ctrl_c, .out = quit_asked },
    });
    defer r.deinit(testing.allocator);
    try r.expectExit(0);
    try pty.expectCount(r.log_text, "succeeded: Attached to testcore (session bot)\n", 2);
    try pty.expectCount(r.log_text, "messages closed", 1);
    try pty.expectContains(r.log_text, "succeeded: Detached from testcore (session bot)\n");
    try pty.expectContains(r.log_text, "succeeded: Ended testcore (session bot)\n");
    for ([_][]const u8{ "Attached", "Detached", "Ended" }) |event| {
        var buf: [32]u8 = undefined;
        try pty.expectCount(r.log_text, try std.mem.print(&buf, "(messages): {s}", .{event}), 0);
    }
    try b.in.expectNone();
}

test "messages: a line copied right before the view closes still reaches the terminal" {
    if (is_windows) return error.SkipZigTest;
    var b: Bare = .{ .in = try .init() };
    defer b.in.deinit();
    defer b.in.killAll();
    var r = try b.run(&.{
        .{ .bytes = line("ls"), .out = "o: open ROM" },
        .{ .bytes = line("messages"), .log = succeeded },
        .{ .bytes = comptime Keys.typed('y') ++ Keys.esc, .log = "messages opened" },
        .{ .bytes = ctrl_c, .log = "messages closed" },
        .{ .bytes = ctrl_c, .out = quit_asked },
    });
    defer r.deinit(testing.allocator);
    try r.expectExit(0);
    try pty.expectCount(r.out.items, "\x1b]52;c;", 1);
}

test "palette: kill, then Esc and an attach elsewhere before it answers: the first ends, and the second is shown" {
    if (is_windows) return error.SkipZigTest;
    for ([_][]const u8{ overGame("kill"), overGame("kill @first") }) |kill| {
        errdefer std.debug.print("{f}\n", .{std.ascii.hexEscape(kill, .lower)});
        var in: Instances = try .init();
        defer in.deinit();
        defer in.killAll();
        const first = try in.start(&.{ "--playable", "--speed", "1", "--rom", rom, "--name", "first" });
        const second = try in.start(&.{ "--playable", "--speed", "1", "--rom", rom, "--name", "second" });
        const typed = try testing.allocator.print("{s}{s}{s}", .{ kill, Keys.esc, overGame("attach @second") });
        defer testing.allocator.free(typed);
        var a: Attached = try .run(&in, &first, Attached.quiet_kitty, &([_]pty.Step{
            .{ .bytes = typed, .log = first_picture },
        } ++ Attached.sessionMenuThen(Keys.typed('d'))));
        defer a.deinit();
        try a.expectEnd(0, "(session second)");
        try Attached.waitUntilUnlisted(&in, &first);
        try Attached.expectRunsOn(&in, &second);
    }
}

test "palette: `attach` exits once an attach that outlived its session is cancelled, and has no ROM explorer meanwhile" {
    if (is_windows) return error.SkipZigTest;
    var in: Instances = try .init();
    defer in.deinit();
    defer in.killAll();
    const first = try in.start(&.{ "--playable", "--speed", "1", "--rom", rom, "--name", "first" });
    _ = try in.start(&.{ "--speed", "1", "--rom", rom, "--name", "stuck", "--option", testcore.hang_key ++ "=1" });
    var a: Attached = try .run(&in, &first, Attached.quiet_kitty, &.{
        .{ .bytes = comptime overGame("kill") ++ Keys.esc ++ overGame("attach @stuck"), .log = first_picture },
        .{ .bytes = comptime Keys.esc ++ text("o"), .out = "Ended testcore (session " },
    });
    defer a.deinit();
    try a.expectEnd(0, "");
    try Attached.waitUntilUnlisted(&in, &first);
    try testing.expect(std.mem.find(u8, a.r.out.items, "open ROM") == null);
}

test "palette: kill is refused while others show the session, and works with --force" {
    if (is_windows) return error.SkipZigTest;
    var in: Instances = try .init();
    defer in.deinit();
    defer in.killAll();
    const id = try in.start(&.{ "--playable", "--rom", rom });
    const socket = try in.waitForOne();
    defer testing.allocator.free(socket);
    var other: ControlClient = try .remote(socket);
    defer other.close();
    try other.send("{\"id\":1,\"cmd\":\"join\"}\n");
    var a: Attached = try .run(&in, &id, Attached.quiet_kitty, &.{
        .{ .bytes = overGame("kill"), .log = first_picture },
        .{ .bytes = comptime text(" --force") ++ enter, .out = "1 other client is watching " },
    });
    defer a.deinit();
    try a.r.expectExit(0);
    try testing.expect(std.mem.find(u8, a.r.out.items, "End for all?") == null);
    try in.waitForNone();
}

test "palette: a whole session from the prompt alone: spawn, attach, pause, step, save a state, kill" {
    if (is_windows) return error.SkipZigTest;
    var b: Bare = .{ .in = try .init() };
    defer b.in.deinit();
    defer b.in.killAll();
    const game: Game = try .init();
    defer game.deinit();
    const spawn = try game.typeSpawn("--playable --speed 1 --name bot");
    defer testing.allocator.free(spawn);
    var r = try b.run(&.{
        .{ .bytes = spawn, .out = "o: open ROM" },
        .{ .bytes = line("attach @bot"), .log = succeeded ++ "started session " },
        .{ .bytes = overGame("pause"), .log = first_picture },
        .{ .bytes = overGame("step 5"), .log = succeeded ++ "paused at frame " },
        .{ .bytes = overGame("save-state \"before the boss\""), .log = succeeded ++ "frame " },
        .{ .bytes = overGame("kill"), .log = succeeded ++ "saved frame " },
        .{ .bytes = ctrl_c, .log = succeeded ++ "Ended testcore (session " },
        .{ .bytes = ctrl_c, .out = quit_asked },
    });
    defer r.deinit(testing.allocator);
    try r.expectExit(0);
    const paused = try std.fmt.parseInt(u64, try after(r.log_text, succeeded ++ "paused at frame "), 10);
    const stepped = try std.fmt.parseInt(u64, try after(r.log_text, succeeded ++ "frame "), 10);
    try testing.expectEqual(paused + 5, stepped);
    const saved = try after(r.log_text, succeeded ++ "saved frame ");
    const colon = std.mem.find(u8, saved, ": ").?;
    try testing.expectEqual(stepped, try std.fmt.parseInt(u64, saved[0..colon], 10));
    try testing.expect(std.mem.find(u8, saved, "before the boss") != null);
    _ = try Io.Dir.cwd().statFile(testing.io, saved[colon + 2 ..], .{});
    try b.in.expectNone();
}

test "palette: a session that isn't shown is driven with '@', from the empty screen and over a game, and never joined" {
    if (is_windows) return error.SkipZigTest;
    var b: Bare = .{ .in = try .init() };
    defer b.in.deinit();
    defer b.in.killAll();
    const bot = try b.in.start(&.{ "--playable", "--paused", "--rom", rom, "--name", "bot" });
    const socket = try b.in.waitForOne();
    defer testing.allocator.free(socket);
    const shown = try b.in.start(&.{ "--playable", "--speed", "1", "--rom", rom, "--name", "shown" });
    var watcher: ControlClient = try .remote(socket);
    defer watcher.close();
    watcher.statuses = true;
    try watcher.send("{\"id\":1,\"cmd\":\"join\"}\n");
    var r = try b.run(&.{
        .{ .bytes = line("step 5"), .out = "o: open ROM" },
        .{ .bytes = Keys.esc, .out = "@<session>" },
        .{ .bytes = line("step @bot 5") },
        .{ .bytes = line("attach @shown"), .log = succeeded ++ "frame 5\n" },
        .{ .bytes = overGame("step @bot 5"), .log = first_picture },
        .{ .bytes = overGame("kill @bot"), .log = succeeded ++ "frame 10\n" },
        .{ .bytes = comptime text(" --force") ++ enter, .log = " failed: 1 other client is watching " },
        .{ .bytes = overGame("detach"), .log = succeeded ++ "Ended testcore (session bot): killed @ 10\n" },
        .{ .bytes = ctrl_c, .out = "Detached from testcore (session " },
        .{ .bytes = ctrl_c, .out = quit_asked },
    });
    defer r.deinit(testing.allocator);
    try r.expectExit(0);
    try pty.expectCount(r.log_text, "Attached to testcore (session ", 1);
    try pty.expectContains(r.log_text, succeeded ++ "Attached to testcore (session shown)\n");
    while (try watcher.line()) |l| try testing.expect(std.mem.find(u8, l, "\"clients\":2") == null);
    try Attached.waitUntilUnlisted(&b.in, &bot);
    try Attached.expectRunsOn(&b.in, &shown);
}

test "palette: `play` and `attach` exit on detach and kill as they do from the quit menu" {
    if (is_windows) return error.SkipZigTest;
    const game: Game = try .init();
    defer game.deinit();
    const Way = struct { name: []const u8, script: []const pty.Step, ends: bool };
    const ways = [_]Way{
        .{ .name = "detach", .script = &.{.{ .bytes = overGame("detach"), .log = first_picture }}, .ends = false },
        .{ .name = "q d", .script = &Attached.sessionMenuThen(Keys.typed('d')), .ends = false },
        .{ .name = "kill", .script = &.{.{ .bytes = overGame("kill"), .log = first_picture }}, .ends = true },
        .{ .name = "q x", .script = &Attached.sessionMenuThen(Keys.typed('x')), .ends = true },
    };
    for ([_]enum { play, attach }{ .play, .attach }) |by| for (ways) |way| {
        errdefer std.debug.print("{t}, left by {s}\n", .{ by, way.name });
        var b: Bare = .{ .in = try .init() };
        defer b.in.deinit();
        defer b.in.killAll();
        if (by == .attach) _ = try b.in.start(&.{ "--playable", "--speed", "1", "--rom", rom, "--name", "bot" });
        var r = try b.runWith(switch (by) {
            .play => &.{ "play", game.rom, "--core", game.core },
            .attach => &.{ "attach", "bot" },
        }, way.script);
        defer r.deinit(testing.allocator);
        try r.expectExit(0);
        const told = r.out.items[try r.leaveAt()..];
        try testing.expectEqual(!way.ends, std.mem.find(u8, told, "Detached from testcore (session ") != null);
        if (way.ends) {
            try b.in.waitForNone();
        } else {
            var l = try b.in.list();
            defer l.deinit();
            try testing.expectEqual(1, l.entries.len);
            try Attached.expectRunsOn(&b.in, l.entries[0].meta.id[0..registry.id_len]);
        }
    };
}

test "palette: a session spawned after `remoo --saves.dir X` saves in X too" {
    if (is_windows) return error.SkipZigTest;
    var b: Bare = .{ .in = try .init() };
    defer b.in.deinit();
    defer b.in.killAll();
    const game: Game = try .init();
    defer game.deinit();
    const spawn = try game.typeSpawn("--playable --paused --name bot");
    defer testing.allocator.free(spawn);
    const saves = try testing.allocator.printSentinel("{s}/my saves", .{Io.Dir.path.dirname(b.in.path).?}, 0);
    defer testing.allocator.free(saves);
    var r = try b.runWith(&.{ "--saves.dir", saves }, &.{
        .{ .bytes = spawn, .out = "o: open ROM" },
        .{ .bytes = line("save-state @bot one"), .log = succeeded ++ "started session " },
        .{ .bytes = ctrl_c, .log = succeeded ++ "saved frame " },
        .{ .bytes = ctrl_c, .out = quit_asked },
    });
    defer r.deinit(testing.allocator);
    try r.expectExit(0);
    const saved = try after(r.log_text, succeeded ++ "saved frame ");
    const path = saved[std.mem.find(u8, saved, ": ").? + 2 ..];
    try testing.expectStringStartsWith(path, saves);
    _ = try Io.Dir.cwd().statFile(testing.io, path, .{});
}

test "palette: a scale and a filter chosen on the empty screen or over a game last through `attach`" {
    if (is_windows) return error.SkipZigTest;
    var b: Bare = .{ .in = try .init() };
    defer b.in.deinit();
    defer b.in.killAll();
    for ([_][]const u8{ "one", "two" }) |name| _ = try b.in.start(&.{ "--playable", "--speed", "1", "--rom", rom, "--name", name });
    const ignored = "; no effect: ASCII graphics\n";
    var r = try b.run(&.{
        .{ .bytes = line("filter smooth"), .out = "o: open ROM" },
        .{ .bytes = line("attach @one"), .log = succeeded ++ "filter smooth\n" },
        .{ .bytes = overGame("scale 3"), .log = first_picture },
        .{ .bytes = overGame("attach @two"), .log = succeeded ++ "scale 3x" ++ ignored },
        .{ .bytes = overGame("scale"), .log = first_picture },
        .{ .bytes = overGame("filter"), .log = succeeded ++ "scale 3x" ++ ignored },
        .{ .bytes = overGame("detach"), .log = succeeded ++ "filter smooth" ++ ignored },
        .{ .bytes = line("scale"), .out = "Detached from testcore (session " },
        .{ .bytes = ctrl_c, .log = succeeded ++ "scale 3x\n" },
        .{ .bytes = ctrl_c, .out = quit_asked },
    });
    defer r.deinit(testing.allocator);
    try r.expectExit(0);
    try pty.expectCount(r.log_text, succeeded ++ "scale 3x" ++ ignored, 2);
}

const Stepping = struct {
    in: *const Instances,
    id: *const registry.Id,

    fn act(s: *const Stepping) pty.Act {
        return .{ .ctx = s, .func = do };
    }

    fn do(ctx: *const anyopaque) anyerror!void {
        const s: *const Stepping = @ptrCast(@alignCast(ctx));
        const d: wait.Deadline = .start(testing.io, "the step to begin");
        while ((try Attached.info(s.in, s.id)).frame <= 1) try d.tick();
    }
};

test "palette: quitting doesn't wait for a step under way, which goes on in a session that isn't shown" {
    if (is_windows) return error.SkipZigTest;
    for ([_]bool{ false, true }) |is_shown| {
        errdefer std.debug.print("shown: {any}\n", .{is_shown});
        var b: Bare = .{ .in = try .init() };
        defer b.in.deinit();
        defer b.in.killAll();
        const id = try b.in.start(&.{ "--playable", "--paused", "--speed", "1", "--rom", rom, "--name", "bot" });
        try b.in.expectRun(&.{ "step", "bot", "1" }, 0, "frame 1\n", "");
        const stepping: Stepping = .{ .in = &b.in, .id = &id };
        const quit = [_]pty.Step{ .{ .bytes = ctrl_c }, .{ .bytes = ctrl_c, .out = quit_asked } };
        var r = if (is_shown)
            try b.runWith(&.{ "attach", "bot" }, &([_]pty.Step{.{ .bytes = overGame("step 1000000"), .log = first_picture, .act = stepping.act() }} ++ quit))
        else
            try b.run(&([_]pty.Step{.{ .bytes = line("step @bot 1000000"), .out = "o: open ROM", .act = stepping.act() }} ++ quit));
        defer r.deinit(testing.allocator);
        try r.expectExit(0);
        try pty.expectContains(r.log_text, ": step ");
        try testing.expect(std.mem.find(u8, r.log_text, succeeded) == null);
        if (is_shown) try b.in.waitForNone() else try Attached.expectRunsOn(&b.in, &id);
    }
}
