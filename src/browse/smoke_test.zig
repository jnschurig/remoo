const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const dirs = @import("../fs/dirs.zig");
const State = @import("../state/State.zig");
const Store = @import("../state/Store.zig");
const catalog = @import("../cores/catalog.zig");
const cores = @import("../cores/store.zig");
const Reader = @import("../gamepad/Reader.zig");
const pty = @import("../testing/pty.zig");
const Instances = @import("../testing/Instances.zig");
const TestPads = @import("../testing/TestPads.zig");
const testcore = @import("testcore_spec");

const Step = pty.Step;
const read_done = "info(app): read ";
const new_game = "info(input): new game: tui mode";
const open_browser: Step = .{ .bytes = "o", .out = "o: open ROM" };
const expectContains = pty.expectContains;

const Tree = struct {
    tmp: testing.TmpDir,
    root: [:0]u8,
    roms: [:0]u8,
    log_path: [:0]u8,
    env: [5][:0]u8,
    in: Instances,
    stall: [:0]const u8 = testcore.stall_key ++ "=0",
    gamepads: [:0]const u8 = Reader.Source.env_name ++ "=none",
    answers_kitty_query: bool = false,

    fn init(gpa: std.mem.Allocator) !Tree {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const io = testing.io;
        try tmp.dir.createDirPath(io, "roms/alpha");
        try tmp.dir.createDirPath(io, "roms/beta");
        try tmp.dir.createDirPath(io, "home");
        try tmp.dir.createDirPath(io, "state");
        for ([_][]const u8{ "roms/beta/inner.sfc", "roms/mario.nes", "roms/zelda.sfc", "roms/readme.txt" }) |f|
            try tmp.dir.writeFile(io, .{ .sub_path = f, .data = "remoo smoke test rom\n" });
        const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
        errdefer gpa.free(root);
        var in: Instances = try .init();
        errdefer in.deinit();
        return .{
            .tmp = tmp,
            .in = in,
            .root = root,
            .roms = try std.Io.Dir.path.joinZ(gpa, &.{ root, "roms" }),
            .log_path = try std.Io.Dir.path.joinZ(gpa, &.{ root, "remoo.log" }),
            .env = .{
                try gpa.printSentinel("HOME={s}/home", .{root}, 0),
                try gpa.printSentinel("XDG_STATE_HOME={s}/state", .{root}, 0),
                try gpa.printSentinel("PWD={s}/roms", .{root}, 0),
                try gpa.printSentinel("XDG_CONFIG_HOME={s}/config", .{root}, 0),
                try gpa.printSentinel("REMOO_RUNTIME_DIR={s}", .{in.path}, 0),
            },
        };
    }

    fn deinit(t: *Tree, gpa: std.mem.Allocator) void {
        for (t.env) |e| gpa.free(e);
        gpa.free(t.log_path);
        gpa.free(t.roms);
        gpa.free(t.root);
        t.tmp.cleanup();
        t.in.deinit();
    }

    fn stateEnv(t: *const Tree, arena: std.mem.Allocator) !dirs.Env {
        return .{ .home = try arena.print("{s}/home", .{t.root}), .xdg_state_home = try arena.print("{s}/state", .{t.root}) };
    }

    fn installCore(t: *const Tree, arena: std.mem.Allocator, name: []const u8) ![]const u8 {
        const io = testing.io;
        const path = try dirs.coresDir(arena, builtin.os.tag, .{ .home = try arena.print("{s}/home", .{t.root}) });
        const dir = try std.Io.Dir.cwd().createDirPathOpen(io, path, .{});
        defer dir.close(io);
        const lib = try std.Io.Dir.cwd().readFileAlloc(io, @import("test_options").test_core_path, arena, .unlimited);
        const store: cores.Store = .{ .io = io, .dir = dir, .path = path, .platform = .native() };
        try cores.installForTest(store, arena, name, lib, null);
        return store.libPath(arena, name);
    }

    fn setActive(t: *const Tree, arena: std.mem.Allocator, console: catalog.Console, name: []const u8) !void {
        var st = try t.loadState(arena);
        var active = st.active_cores orelse @TypeOf(st.active_cores.?){};
        active.set(console, try .init(name));
        st.active_cores = active;
        try t.saveState(arena, st);
    }

    fn command(t: *Tree, gpa: std.mem.Allocator, args: []const [:0]const u8) !pty.Run {
        const all = try std.mem.concat(gpa, [:0]const u8, &.{ args, &.{ "--no-config", "--log-file", t.log_path } });
        defer gpa.free(all);
        const env = [_][:0]const u8{ t.env[0], t.env[1], t.env[2], t.env[3], t.env[4] };
        return pty.runRemoo(gpa, .{ .args = all, .log_path = t.log_path, .env = &env, .cwd = t.roms }, &.{});
    }

    fn savesHas(t: *Tree, gpa: std.mem.Allocator, sub: []const u8) !bool {
        const home = try gpa.print("{s}/home", .{t.root});
        defer gpa.free(home);
        const dd = try dirs.dataDir(gpa, builtin.os.tag, .{ .home = home });
        defer gpa.free(dd);
        const p = try std.Io.Dir.path.join(gpa, &.{ dd, sub });
        defer gpa.free(p);
        _ = std.Io.Dir.cwd().statFile(testing.io, p, .{}) catch |err| switch (err) {
            error.FileNotFound => return false,
            else => return err,
        };
        return true;
    }

    fn saveState(t: *const Tree, gpa: std.mem.Allocator, st: State) !void {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        try Store.saveForTest(gpa, try t.stateEnv(arena.allocator()), st);
    }

    fn loadState(t: *const Tree, arena: std.mem.Allocator) !State {
        return Store.loadForTest(arena, try t.stateEnv(arena));
    }

    fn run(t: *Tree, gpa: std.mem.Allocator, script: []const Step) !pty.Run {
        return t.runWith(gpa, &.{}, script);
    }

    fn runWith(t: *Tree, gpa: std.mem.Allocator, extra: []const [:0]const u8, script: []const Step) !pty.Run {
        const base = [_][:0]const u8{ "--renderer", "ascii", "--no-audio", "--no-config", "--verbose", "--log-file", t.log_path };
        var args: [base.len + 4][:0]const u8 = undefined;
        @memcpy(args[0..extra.len], extra);
        @memcpy(args[extra.len..][0..base.len], &base);
        const env = [_][:0]const u8{ t.env[0], t.env[1], t.env[2], t.env[3], t.env[4], t.stall, t.gamepads };
        return pty.runRemoo(gpa, .{ .args = args[0 .. extra.len + base.len], .log_path = t.log_path, .env = &env, .cwd = t.roms, .answers_kitty_query = t.answers_kitty_query }, script);
    }

    fn runWithCore(t: *Tree, gpa: std.mem.Allocator, script: []const Step) !pty.Run {
        return t.runWithCoreAnd(gpa, &.{}, script);
    }

    fn runWithCoreAnd(t: *Tree, gpa: std.mem.Allocator, extra: []const [:0]const u8, script: []const Step) !pty.Run {
        const rel = @import("test_options").test_core_path;
        const real = try std.Io.Dir.cwd().realPathFileAlloc(testing.io, rel, gpa);
        defer gpa.free(real);
        const core = try gpa.dupeSentinel(u8, real, 0);
        defer gpa.free(core);
        const all = try std.mem.concat(gpa, [:0]const u8, &.{ &.{ "--core", core }, extra });
        defer gpa.free(all);
        return t.runWith(gpa, all, script);
    }
};

test "browser: lists dirs first, enters and leaves, filters, completes a path, quits" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    var t: Tree = try .init(gpa);
    defer t.deinit(gpa);

    var r = try t.run(gpa, &.{
        open_browser,
        .{ .bytes = "j", .log = read_done },
        .{ .bytes = "l", .log = "debug(app): input: \"j\"" },
        .{ .bytes = "h", .log = read_done },
        .{ .bytes = "l", .log = read_done },
        .{ .bytes = "h", .log = read_done },
        .{ .bytes = "/zel", .log = read_done },
        .{ .bytes = "\r", .log = "debug(browse): search opened" },
        .{ .bytes = "\x1b", .log = "debug(browse): search kept" },
        .{ .bytes = ":al", .log = "debug(browse): filter cleared" },
        .{ .bytes = "\t", .log = "debug(browse): path prompt opened" },
        .{ .bytes = "\r", .log = read_done },
        .{ .bytes = " ", .log = "info(browse): path prompt: directory " },
        .{ .bytes = "q", .log = "info(browse): menu opened" },
        .{ .bytes = "\r", .log = "info(browse): box: quit" },
    });
    defer r.deinit(gpa);
    try r.expectExit(0);

    const out = r.out.items;
    const alpha = std.mem.find(u8, out, "alpha/") orelse return error.NoAlpha;
    const mario = std.mem.find(u8, out, "mario") orelse return error.NoMario;
    try testing.expect(alpha < mario);
    try testing.expect(std.mem.find(u8, out, "readme") == null);

    const log_text = r.log_text;
    var buf: [1024]u8 = undefined;
    try expectContains(log_text, try std.mem.print(&buf, "info(app): no saved directory or roms.dir: starting in the working directory {s}\n", .{t.roms}));
    try expectContains(log_text, try std.mem.print(&buf, "info(app): read {s}: 4 entries", .{t.roms}));
    const beta = try std.mem.print(&buf, "info(app): read {s}/beta: 1 entries", .{t.roms});
    try pty.expectCount(log_text, beta, 2);
    try expectContains(log_text, "debug(browse): search kept: 1 of 4 shown");
    try expectContains(log_text, "debug(browse): filter cleared");
    try expectContains(log_text, try std.mem.print(&buf, "info(browse): path prompt: directory {s}/alpha", .{t.roms}));
    try expectContains(log_text, try std.mem.print(&buf, "info(app): read {s}/alpha: 0 entries", .{t.roms}));
    try expectContains(log_text, "info(browse): quit confirmed");
}

test "browser: a saved directory that is gone opens the working directory with a notice" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    var t: Tree = try .init(gpa);
    defer t.deinit(gpa);
    const gone = try gpa.print("{s}/gone", .{t.root});
    defer gpa.free(gone);
    try t.saveState(gpa, .{ .dir = .{ .path = gone } });

    var r = try t.run(gpa, &.{
        open_browser,
        .{ .bytes = " ", .log = read_done },
        .{ .bytes = "q", .log = "info(browse): menu opened" },
        .{ .bytes = "\r", .log = "info(browse): box: quit" },
    });
    defer r.deinit(gpa);
    try r.expectExit(0);

    var buf: [1024]u8 = undefined;
    try expectContains(r.log_text, try std.mem.print(&buf, "info(app): starting in the saved directory {s}\n", .{gone}));
    try expectContains(r.log_text, try std.mem.print(&buf, "warning(messages): Unreadable: {s} (no such directory)", .{gone}));
    try expectContains(r.log_text, try std.mem.print(&buf, "info(app): read {s}: 4 entries", .{t.roms}));
    try pty.expectBetween(r.out.items, 0, r.out.items.len, "Unreadable: ");
}

test "browser: roms.dir is the start directory without a saved one, and ~ goes back to it; a missing one falls back with a notice" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    var t: Tree = try .init(gpa);
    defer t.deinit(gpa);
    const beta = try gpa.printSentinel("{s}/beta", .{t.roms}, 0);
    defer gpa.free(beta);

    var r = try t.runWith(gpa, &.{ "--roms.dir", beta }, &.{
        open_browser,
        .{ .bytes = "h", .log = read_done },
        .{ .bytes = "~", .log = read_done },
        .{ .bytes = " ", .log = read_done },
        .{ .bytes = "q", .log = "info(browse): menu opened" },
        .{ .bytes = "\r", .log = "info(browse): box: quit" },
    });
    defer r.deinit(gpa);
    try r.expectExit(0);
    var buf: [1024]u8 = undefined;
    try expectContains(r.log_text, try std.mem.print(&buf, "info(app): starting in roms.dir {s}\n", .{beta}));
    try pty.expectCount(r.log_text, try std.mem.print(&buf, "info(app): read {s}: 1 entries", .{beta}), 2);
    try expectContains(r.log_text, try std.mem.print(&buf, "info(app): read {s}: 4 entries", .{t.roms}));

    const gone = try gpa.printSentinel("{s}/gone", .{t.root}, 0);
    defer gpa.free(gone);
    var m = try t.runWith(gpa, &.{ "--roms.dir", gone }, &.{
        open_browser,
        .{ .bytes = " ", .log = read_done },
        .{ .bytes = "q", .log = "info(browse): menu opened" },
        .{ .bytes = "\r", .log = "info(browse): box: quit" },
    });
    defer m.deinit(gpa);
    try m.expectExit(0);
    try expectContains(m.log_text, try std.mem.print(&buf, "warning(messages): Unreadable: roms.dir {s} (no such directory)", .{gone}));
    try expectContains(m.log_text, try std.mem.print(&buf, "info(app): read {s}: 4 entries", .{t.roms}));
    try pty.expectBetween(m.out.items, 0, m.out.items.len, "Unreadable: roms.dir ");
}

test "browser: without key releases, a game starts in game mode when a gamepad is connected" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    var t: Tree = try .init(gpa);
    defer t.deinit(gpa);
    const pads: TestPads = try .init(&t.in);
    defer pads.deinit();
    try pads.write("connect 1\n");
    t.gamepads = pads.env;

    var r = try t.runWithCore(gpa, &.{
        .{ .bytes = "", .out = "TUI  GAMEPAD ONLY" },
        .{ .bytes = "o" },
        .{ .bytes = "jj", .log = read_done },
        .{ .bytes = "\r", .log = "debug(app): input: \"jj\"" },
        .{ .bytes = " ", .out = "GAME  GAMEPAD ONLY" },
        .{ .bytes = "q", .log = "info(input): menu opened" },
        .{ .bytes = "q", .log = "info(input): quit menu opened" },
    });
    defer r.deinit(gpa);
    try r.expectExit(0);
    try expectContains(r.log_text, "info(input): new game: game mode");
}

test "browser: an on-screen keyboard, which sends plain characters in the kitty protocol, searches, launches, and uses the menu, the palette, a box and a panel" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    var t: Tree = try .init(gpa);
    defer t.deinit(gpa);
    t.answers_kitty_query = true;
    const enter = "\x1b[13u";
    var r = try t.runWithCoreAnd(gpa, &.{ "--keyboard", "kitty" }, &.{
        open_browser,
        .{ .bytes = "/", .log = read_done },
        .{ .bytes = "mario" ++ enter, .log = "debug(browse): search opened" },
        .{ .bytes = enter, .log = "debug(browse): search kept: 1 of 4 shown" },
        .{ .bytes = "l", .log = "info(input): new game: game mode" },
        .{ .bytes = " ", .out = "NO GAME KEYS" },
        .{ .bytes = ":", .log = "info(input): menu opened" },
        .{ .bytes = "pause" ++ enter, .log = "command prompt opened" },
        .{ .bytes = "\x1b", .log = "succeeded: " },
        .{ .bytes = " ", .log = "info(input): mode: tui" },
        .{ .bytes = "r", .log = "info(input): menu opened" },
        .{ .bytes = "n", .log = "info(input): box: reset_prompt" },
        .{ .bytes = " ", .log = "info(input): reset cancelled" },
        .{ .bytes = ":", .log = "info(input): menu opened" },
        .{ .bytes = "messages" ++ enter, .log = "command prompt opened" },
        .{ .bytes = " ", .out = "No game keys" },
        .{ .bytes = " ", .out = "NO GAME KEYS" },
        .{ .bytes = "c", .log = "info(input): menu opened" },
        .{ .bytes = " ", .log = "info(controls): controls opened from tui_mode" },
        .{ .bytes = " ", .log = "controls closed" },
        .{ .bytes = "q", .log = "info(input): menu opened" },
        .{ .bytes = "q", .log = "info(input): quit menu opened" },
    });
    defer r.deinit(gpa);
    try r.expectExit(0);
    try expectContains(r.log_text, "debug(play): asking the terminal");
    try pty.expectCount(r.log_text, "isn't active", 0);
}

test "browser: launches, returns with e, resumes with i, switches games, resets; the next run starts where it launched" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    var t: Tree = try .init(gpa);
    defer t.deinit(gpa);

    var r = try t.runWithCore(gpa, &.{
        open_browser,
        .{ .bytes = "jj", .log = read_done },
        .{ .bytes = "\r", .log = "debug(app): input: \"jj\"" },
        .{ .bytes = "o", .log = new_game },
        .{ .bytes = "i", .log = read_done },
        .{ .bytes = "o", .log = "info(app): back to the game, running" },
        .{ .bytes = "k", .log = read_done },
        .{ .bytes = "l", .log = "debug(app): input: \"k\"" },
        .{ .bytes = "\r", .log = read_done },
        .{ .bytes = "\r", .log = "info(browse): box: switch_game" },
        .{ .bytes = " ", .log = new_game },
        .{ .bytes = "r", .log = "info(input): menu opened" },
        .{ .bytes = "\r", .log = "info(input): box: reset_prompt" },
        .{ .bytes = " ", .log = "info(play): reset" },
        .{ .bytes = "q", .log = "info(input): menu opened" },
        .{ .bytes = "q", .log = "info(input): quit menu opened" },
    });
    defer r.deinit(gpa);
    try r.expectExit(0);

    const log_text = r.log_text;
    var buf: [1024]u8 = undefined;
    const mario = try gpa.print("{s}/mario.nes", .{t.roms});
    defer gpa.free(mario);
    const inner = try gpa.print("{s}/beta/inner.sfc", .{t.roms});
    defer gpa.free(inner);

    try expectContains(log_text, try std.mem.print(&buf, "info(app): launched {s} with ", .{mario}));
    try expectContains(log_text, "info(app): to the ROM explorer: game paused\n");
    if (std.mem.count(u8, log_text, try std.mem.print(&buf, "info(app): read {s}: 4 entries", .{t.roms})) < 3) {
        std.debug.print("expected the start and two returns to read roms:\n{s}\n", .{log_text});
        return error.TestUnexpectedResult;
    }
    try expectContains(log_text, "info(app): back to the game, running");
    try expectContains(log_text, "info(browse): switch confirmed");
    try expectContains(log_text, try std.mem.print(&buf, "info(app): stopping {s}\n", .{mario}));
    try expectContains(log_text, try std.mem.print(&buf, "info(app): launched {s} with ", .{inner}));
    try expectContains(log_text, "info(play): saves: in ");
    try expectContains(log_text, " as nes/mario\n");
    const stopped = std.mem.find(u8, log_text, try std.mem.print(&buf, "info(app): stopping {s}\n", .{mario})).?;
    try testing.expect(stopped < std.mem.find(u8, log_text, try std.mem.print(&buf, "info(app): launched {s} with ", .{inner})).?);
    const mario_gone = std.mem.find(u8, log_text, ": gone (kill, frame ") orelse std.mem.find(u8, log_text, ": gone (quit, frame ") orelse return error.NotGone;
    const inner_saves = std.mem.find(u8, log_text, " as snes/inner\n") orelse return error.NoInnerSaves;
    try testing.expect(std.mem.find(u8, log_text[0..mario_gone], "info(saves): wrote states/nes/mario/resume.state (") != null);
    try testing.expect(std.mem.find(u8, log_text[0..mario_gone], "info(saves): wrote saves/nes/mario.srm (") != null);
    try testing.expect(mario_gone < inner_saves);
    try testing.expect(try t.savesHas(gpa, "states/nes/mario/resume.state"));
    try testing.expect(try t.savesHas(gpa, "saves/nes/mario.srm"));
    try testing.expect(try t.savesHas(gpa, "states/snes/inner/resume.state"));
    try pty.expectCount(log_text, "info(libretro): loaded ", 2);
    try expectContains(log_text, "info(input): reset confirmed");
    try expectContains(log_text, "info(input): quit\n");

    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const saved = try t.loadState(arena.allocator());
    const beta = try gpa.print("{s}/beta", .{t.roms});
    defer gpa.free(beta);
    try testing.expectEqualStrings(beta, (saved.dir orelse return error.NothingSaved).path);
    try testing.expectEqualStrings(inner, (saved.last_rom orelse return error.NothingSaved).path);

    var again = try t.run(gpa, &.{
        open_browser,
        .{ .bytes = " ", .log = read_done },
        .{ .bytes = "q", .log = "info(browse): menu opened" },
        .{ .bytes = "\r", .log = "info(browse): box: quit" },
    });
    defer again.deinit(gpa);
    try again.expectExit(0);
    try expectContains(again.log_text, try std.mem.print(&buf, "info(app): starting in the saved directory {s}\n", .{beta}));
    try expectContains(again.log_text, try std.mem.print(&buf, "info(app): read {s}: 1 entries", .{beta}));
}

fn act(t: *const Tree, comptime f: fn (in: *const Instances) anyerror!void) pty.Act {
    return .{ .ctx = &t.in, .func = struct {
        fn call(ctx: *const anyopaque) anyerror!void {
            return f(@ptrCast(@alignCast(ctx)));
        }
    }.call };
}

fn noGame(in: *const Instances) !void {
    try in.expectNoFiles();
}

fn killShown(in: *const Instances) !void {
    try in.expectCommand(&.{ "info", "--json" }, 0, "\"kind\":\"browser\"");
    try in.expectCommand(&.{ "kill", "--force" }, 0, "");
}

fn killCovered(in: *const Instances) !void {
    try in.expectCommand(&.{ "info", "--json" }, 0, "\"covered\":true");
    try in.expectCommand(&.{ "step", "1" }, 1, "covered");
    try in.expectCommand(&.{ "kill", "--force" }, 0, "");
}

test "browser: a game is an instance while it is loaded; kill unloads it and leaves the empty screen, the browser, or the controls screen, open" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    var t: Tree = try .init(gpa);
    defer t.deinit(gpa);
    const ending = ": killed @ ";
    const gone = ": gone (kill, frame ";
    var r = try t.runWithCore(gpa, &.{
        open_browser,
        .{ .bytes = "jj", .log = read_done },
        .{ .bytes = "\r", .log = "debug(app): input: \"jj\"" },
        .{ .bytes = "", .log = new_game, .act = act(&t, killShown) },
        .{ .bytes = "o", .log = ending },
        .{ .bytes = "", .log = read_done, .act = act(&t, noGame) },
        .{ .bytes = "\r" },
        .{ .bytes = "o", .log = new_game },
        .{ .bytes = "", .log = read_done, .act = act(&t, killCovered) },
        .{ .bytes = "\r", .log = ending },
        .{ .bytes = " ", .log = new_game },
        .{ .bytes = "c", .log = "info(input): menu opened" },
        .{ .bytes = "", .log = "info(controls): controls opened from tui_mode", .act = act(&t, killCovered) },
        .{ .bytes = " ", .log = ending },
        .{ .bytes = "o", .log = "info(controls): controls closed: back to " },
        .{ .bytes = " ", .log = read_done },
        .{ .bytes = "q", .log = "info(browse): menu opened" },
        .{ .bytes = "\r", .log = "info(browse): box: quit" },
    });
    defer r.deinit(gpa);
    try r.expectExit(0);
    try pty.expectCount(r.log_text, gone, 3);
    try pty.expectCount(r.log_text, "info(app): launched ", 3);
    try testing.expect(try t.savesHas(gpa, "states/nes/mario/resume.state"));
    try testing.expect(try t.savesHas(gpa, "saves/nes/mario.srm"));
    try t.in.expectNoFiles();
}

test "browser: roms.open_last launches the last ROM played; a missing one opens its directory with a notice" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    var t: Tree = try .init(gpa);
    defer t.deinit(gpa);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const core = try t.installCore(arena.allocator(), "fceumm");
    const mario = try gpa.print("{s}/mario.nes", .{t.roms});
    defer gpa.free(mario);
    try t.saveState(gpa, .{ .last_rom = .{ .path = mario, .core = "/cores/used_last.so" } });

    var r = try t.runWith(gpa, &.{ "--roms.open_last", "true" }, &.{
        .{ .bytes = " ", .log = new_game },
        .{ .bytes = "q", .log = "info(input): menu opened" },
        .{ .bytes = "q", .log = "info(input): quit menu opened" },
    });
    defer r.deinit(gpa);
    try r.expectExit(0);
    var buf: [1024]u8 = undefined;
    try expectContains(r.log_text, try std.mem.print(&buf, "info(app): roms.open_last: launching {s}\n", .{mario}));
    try expectContains(r.log_text, try std.mem.print(&buf, "info(app): launched {s} with {s}\n", .{ mario, core }));
    const saved = try t.loadState(arena.allocator());
    try testing.expectEqualStrings(t.roms, (saved.dir orelse return error.NothingSaved).path);
    try testing.expectEqualStrings(core, (saved.last_rom orelse return error.NothingSaved).core);

    var again = try t.runWith(gpa, &.{ "--roms.open_last", "true" }, &.{
        .{ .bytes = " ", .log = "info(saves): load resume: loaded states/nes/mario/resume.state (" },
        .{ .bytes = "q", .log = "info(input): menu opened" },
        .{ .bytes = "x", .log = "info(input): quit menu opened" },
        .{ .bytes = "o", .out = "Ended mario" },
        .{ .bytes = " ", .log = read_done },
        .{ .bytes = "q", .log = "info(browse): menu opened" },
        .{ .bytes = "\r", .log = "info(browse): box: quit" },
    });
    defer again.deinit(gpa);
    try again.expectExit(0);
    try expectContains(again.log_text, "info(input): end the session");
    try pty.expectCount(again.log_text, "info(saves): wrote states/nes/mario/resume.state (", 2);

    const gone = try gpa.print("{s}/beta/gone.sfc", .{t.roms});
    defer gpa.free(gone);
    try t.saveState(gpa, .{ .last_rom = .{ .path = gone, .core = core } });
    var m = try t.runWith(gpa, &.{ "--roms.open_last", "true" }, &.{
        .{ .bytes = " ", .log = read_done },
        .{ .bytes = "q", .log = "info(browse): menu opened" },
        .{ .bytes = "\r", .log = "info(browse): box: quit" },
    });
    defer m.deinit(gpa);
    try m.expectExit(0);
    try expectContains(m.log_text, "warning(messages): Last ROM missing: gone.sfc");
    try expectContains(m.log_text, try std.mem.print(&buf, "info(app): read {s}/beta: 1 entries", .{t.roms}));
    try pty.expectCount(m.log_text, "info(app): launched ", 2);
    try pty.expectBetween(m.out.items, 0, m.out.items.len, "Last ROM missing: gone.sfc");
}

const nestopia_is_active = "info(cores): core nestopia: the active core for NES (";

fn killShownAndChoose(in: *const Instances) !void {
    const t: *const Tree = @alignCast(@fieldParentPtr("in", in));
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    try t.setActive(arena.allocator(), .nes, "nestopia");
    try killShown(in);
}

test "browser: a core made active by another process counts from the next launch, and after a restart" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    var t: Tree = try .init(gpa);
    defer t.deinit(gpa);
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const fceumm = try t.installCore(arena, "fceumm");
    const nestopia = try t.installCore(arena, "nestopia");

    var r = try t.run(gpa, &.{
        open_browser,
        .{ .bytes = "jj", .log = read_done },
        .{ .bytes = "\r", .log = "debug(app): input: \"jj\"" },
        .{ .bytes = "", .log = new_game, .act = act(&t, killShownAndChoose) },
        .{ .bytes = "o", .log = ": killed @ " },
        .{ .bytes = "\r", .log = read_done },
        .{ .bytes = " ", .log = new_game },
        .{ .bytes = "q", .log = "info(input): menu opened" },
        .{ .bytes = "q", .log = "info(input): quit menu opened" },
    });
    defer r.deinit(gpa);
    try r.expectExit(0);
    const first = std.mem.find(u8, r.log_text, try arena.print("mario.nes with {s}\n", .{fceumm})) orelse return error.NotTheDefault;
    const second = std.mem.find(u8, r.log_text, try arena.print("mario.nes with {s}\n", .{nestopia})) orelse return error.NotTheActive;
    try testing.expect(first < second);
    try expectContains(r.log_text, "info(cores): core fceumm: the default core for NES (");
    try expectContains(r.log_text, nestopia_is_active);
    try testing.expectEqualStrings("nestopia", (try t.loadState(arena)).active_cores.?.nes.?.slice());

    var again = try t.runWith(gpa, &.{ "--roms.open_last", "true" }, &.{
        .{ .bytes = " ", .log = new_game },
        .{ .bytes = "q", .log = "info(input): menu opened" },
        .{ .bytes = "q", .log = "info(input): quit menu opened" },
    });
    defer again.deinit(gpa);
    try again.expectExit(0);
    try pty.expectCount(again.log_text, try arena.print("mario.nes with {s}\n", .{nestopia}), 2);
}

test "browser: an active core that is gone is named, and its download offered" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    var t: Tree = try .init(gpa);
    defer t.deinit(gpa);
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    _ = try t.installCore(arena, "fceumm");
    try t.setActive(arena, .nes, "mesen");

    var r = try t.run(gpa, &.{
        open_browser,
        .{ .bytes = "jj", .log = read_done },
        .{ .bytes = "\r", .log = "debug(app): input: \"jj\"" },
        .{ .bytes = "x", .out = "NES uses mesen, which isn't downloaded" },
        .{ .bytes = " ", .log = "info(browse): install declined" },
        .{ .bytes = "q", .log = "info(browse): menu opened" },
        .{ .bytes = "\r", .log = "info(browse): box: quit" },
    });
    defer r.deinit(gpa);
    try r.expectExit(0);
    try expectContains(r.out.items, "Install mesen from the libretro buildbot?");
    try testing.expect(std.mem.find(u8, r.log_text, "info(app): launched ") == null);

    var p = try t.command(gpa, &.{ "play", "mario.nes", "--renderer", "ascii", "--no-audio" });
    defer p.deinit(gpa);
    try p.expectExit(1);
    try expectContains(p.out.items, "remoo: NES uses mesen, which isn't downloaded; run: remoo core install mesen");
}

test "play and run --playable follow the active core; a plain run doesn't; --core beats it and leaves it active" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    const play = [_][:0]const u8{ "play", "mario.nes", "--renderer", "ascii", "--no-audio", "--duration", "0.2" };
    const run = [_][:0]const u8{ "run", "--headless", "--rom", "mario.nes", "--frames", "1" };
    const default = "info(cores): core fceumm: the default core for NES (";
    const flag = "info(cores): core fceumm: --core (";
    for ([_]struct { []const [:0]const u8, []const u8 }{
        .{ &play, nestopia_is_active },
        .{ &(play ++ .{ "--core", "nes" }), nestopia_is_active },
        .{ &(play ++ .{ "--core", "fceumm" }), flag },
        .{ &(run ++ .{"--playable"}), nestopia_is_active },
        .{ &(run ++ .{ "--playable", "--core", "nes" }), nestopia_is_active },
        .{ &run, default },
        .{ &(run ++ .{ "--core", "nes" }), default },
    }) |case| {
        var t: Tree = try .init(gpa);
        defer t.deinit(gpa);
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        for ([_][]const u8{ "fceumm", "nestopia" }) |name| _ = try t.installCore(arena, name);
        try t.setActive(arena, .nes, "nestopia");
        var r = try t.command(gpa, case[0]);
        defer r.deinit(gpa);
        try r.expectExit(0);
        try expectContains(r.log_text, case[1]);
        for ([_][]const u8{ nestopia_is_active, default, flag }) |other| {
            if (!std.mem.eql(u8, other, case[1])) try testing.expect(std.mem.find(u8, r.log_text, other) == null);
        }
        try testing.expectEqualStrings("nestopia", (try t.loadState(arena)).active_cores.?.nes.?.slice());
    }
}

test "browser: its own leader menu has no save or load items; quitting from it still writes the resume state" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    var t: Tree = try .init(gpa);
    defer t.deinit(gpa);

    var r = try t.runWithCore(gpa, &.{
        open_browser,
        .{ .bytes = "jj", .log = read_done },
        .{ .bytes = "\r", .log = "debug(app): input: \"jj\"" },
        .{ .bytes = "o", .log = new_game },
        .{ .bytes = " ", .log = read_done },
        .{ .bytes = "sl", .log = "info(browse): menu opened" },
        .{ .bytes = "q", .log = "debug(app): input: \"sl\"" },
        .{ .bytes = "\r", .log = "info(browse): box: quit" },
    });
    defer r.deinit(gpa);
    try r.expectExit(0);
    if (std.mem.find(u8, r.log_text, "_menu opened") != null) return error.StateMenuOpened;
    if (std.mem.find(u8, r.out.items, "save state") != null) return error.SaveItemShown;
    try expectContains(r.log_text, "info(saves): wrote states/nes/mario/resume.state (");
    try testing.expect(try t.savesHas(gpa, "states/nes/mario/resume.state"));
    try testing.expect(try t.savesHas(gpa, "saves/nes/mario.srm"));
}

test "browser: a draw that fails because the terminal is gone, before any SIGHUP, still writes both saves" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    var t: Tree = try .init(gpa);
    defer t.deinit(gpa);
    t.stall = testcore.stall_key ++ "=30";

    var r = try t.runWithCore(gpa, &.{
        open_browser,
        .{ .bytes = "jj", .log = read_done },
        .{ .bytes = "\r", .log = "debug(app): input: \"jj\"" },
        .{ .bytes = "", .log = "remoo test core: stalling after 30 frames", .hangup = .without_sighup },
    });
    defer r.deinit(gpa);
    try t.in.waitForNone();
    try testing.expect(try t.savesHas(gpa, "states/nes/mario/resume.state"));
    try testing.expect(try t.savesHas(gpa, "saves/nes/mario.srm"));
}

test "browser: a launch that fails shows why and loads nothing" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    var t: Tree = try .init(gpa);
    defer t.deinit(gpa);

    var r = try t.run(gpa, &.{
        open_browser,
        .{ .bytes = "jj", .log = read_done },
        .{ .bytes = "\r", .log = "debug(app): input: \"jj\"" },
        .{ .bytes = "x", .log = "info(browse): box: install" },
        .{ .bytes = " ", .log = "info(browse): install declined" },
        .{ .bytes = "q", .log = "info(browse): menu opened" },
        .{ .bytes = "\r", .log = "info(browse): box: quit" },
    });
    defer r.deinit(gpa);
    try r.expectExit(0);
    try expectContains(r.log_text, "info(browse): install declined");
    try expectContains(r.log_text, "dropped: ");
    try testing.expect(std.mem.find(u8, r.log_text, "info(app): launched ") == null);
    try pty.expectBetween(r.out.items, 0, r.out.items.len, "from the libretro buildbot?");
}

test "empty screen: help, the browser closed again with Esc, controls, and both ways to quit" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    var t: Tree = try .init(gpa);
    defer t.deinit(gpa);

    var r = try t.run(gpa, &.{
        .{ .bytes = "?", .out = "o: open ROM" },
        .{ .bytes = "x", .out = "quit (twice)" },
        open_browser,
        .{ .bytes = "\x1b", .log = read_done },
        .{ .bytes = " ", .log = "info(app): back to the empty screen" },
        .{ .bytes = "c", .log = "info(input): menu opened" },
        .{ .bytes = " ", .log = "info(controls): controls opened from browser" },
        .{ .bytes = "sp.", .log = "info(controls): controls closed" },
        .{ .bytes = "\x03", .log = "debug(app): input: \"sp.\"" },
        .{ .bytes = "\x03", .log = "info(input): Ctrl-C: press it again to quit" },
    });
    defer r.deinit(gpa);
    try r.expectExit(0);
    try testing.expect(std.mem.find(u8, r.log_text, "_menu opened") == null);

    var again = try t.run(gpa, &.{
        .{ .bytes = " ", .out = "o: open ROM" },
        .{ .bytes = "q", .log = "info(input): menu opened" },
        .{ .bytes = "q", .log = "info(input): quit menu opened" },
    });
    defer again.deinit(gpa);
    try again.expectExit(0);
}

test "empty screen: after a detach the session keeps running and another game can be launched" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    var t: Tree = try .init(gpa);
    defer t.deinit(gpa);
    defer t.in.killAll();

    var r = try t.runWithCore(gpa, &.{
        open_browser,
        .{ .bytes = "jj", .log = read_done },
        .{ .bytes = "\r", .log = "debug(app): input: \"jj\"" },
        .{ .bytes = " ", .log = "info(client): first picture" },
        .{ .bytes = "q", .log = "info(input): menu opened" },
        .{ .bytes = "d", .log = "info(input): quit menu opened" },
        .{ .bytes = "o", .out = "Detached from mario (session " },
        .{ .bytes = "j", .log = read_done },
        .{ .bytes = "\r", .log = "debug(app): input: \"j\"" },
        .{ .bytes = " ", .log = "info(client): first picture" },
        .{ .bytes = "q", .log = "info(input): menu opened" },
        .{ .bytes = "q", .log = "info(input): quit menu opened" },
    });
    defer r.deinit(gpa);
    try r.expectExit(0);
    try pty.expectCount(r.log_text, "info(app): launched ", 2);
    try expectContains(r.log_text, "zelda.sfc with ");
    var left = try t.in.list();
    defer left.deinit();
    try testing.expectEqual(1, left.entries.len);
    try testing.expect(std.mem.endsWith(u8, left.entries[0].meta.rom, "mario.nes"));
}

test "browser: a session that can't start says why in the browser, and nothing is loaded" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    var t: Tree = try .init(gpa);
    defer t.deinit(gpa);
    const bad = try gpa.printSentinel("{s}/readme.txt", .{t.roms}, 0);
    defer gpa.free(bad);

    var r = try t.runWith(gpa, &.{ "--core", bad }, &.{
        open_browser,
        .{ .bytes = "jj", .log = read_done },
        .{ .bytes = "\r", .log = "debug(app): input: \"jj\"" },
        .{ .bytes = "x", .out = "Core: readme" },
        .{ .bytes = "\x1b", .log = "debug(app): input: \"x\"" },
        .{ .bytes = " ", .log = "info(app): back to the empty screen" },
        .{ .bytes = "q", .log = "info(input): menu opened" },
        .{ .bytes = "q", .log = "info(input): quit menu opened" },
    });
    defer r.deinit(gpa);
    try r.expectExit(0);
    try expectContains(r.log_text, "error(app): cannot launch ");
    try pty.expectCount(r.log_text, "error(messages): Launch failed: mario (readme: ", 1);
    try testing.expect(std.mem.find(u8, r.log_text, "info(app): launched ") == null);
    try t.in.expectNone();
}

fn nextSecond(_: *const Instances) !void {
    try Instances.waitForNextSecond();
}

fn startOutside(in: *const Instances) !void {
    _ = try in.start(&.{ "--rom", @import("test_options").testcore_rom, "--speed", "1", "--name", "outside" });
}

test "session explorer: two games started, switched, detached, attached again and ended; one started elsewhere appears" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    var t: Tree = try .init(gpa);
    defer t.deinit(gpa);
    defer t.in.killAll();
    const picture = "info(client): first picture";
    const opened = "info(browse): session explorer opened";
    const menu: [2]Step = .{
        .{ .bytes = "q", .log = "info(input): menu opened" },
        .{ .bytes = "s", .log = "info(input): quit menu opened" },
    };

    var r = try t.runWithCore(gpa, &([_]Step{
        open_browser,
        .{ .bytes = "jj", .log = read_done },
        .{ .bytes = "\r", .log = "debug(app): input: \"jj\"" },
        .{ .bytes = " ", .log = picture },
    } ++ menu ++ [_]Step{
        .{ .bytes = "d", .log = opened, .out = "here" },
        .{ .bytes = "\x1b", .out = "Detached from mario (session " },
        .{ .bytes = "o", .log = "info(browse): session explorer closed", .act = act(&t, nextSecond) },
        .{ .bytes = "j", .log = read_done },
        .{ .bytes = "\r", .log = "debug(app): input: \"j\"" },
        .{ .bytes = " ", .log = picture },
    } ++ menu ++ [_]Step{
        .{ .bytes = "ga", .log = opened, .out = "here" },
        .{ .bytes = "o", .log = picture },
        .{ .bytes = " ", .log = read_done },
        .{ .bytes = "q", .log = "info(browse): menu opened" },
        .{ .bytes = "s", .log = "info(browse): box: quit" },
        .{ .bytes = "Ga", .log = opened, .out = "here" },
        .{ .bytes = " ", .log = picture },
    } ++ menu ++ [_]Step{
        .{ .bytes = "", .log = opened, .out = "here", .act = act(&t, startOutside) },
        .{ .bytes = "x", .out = "outside" },
        .{ .bytes = "\r", .out = "End zelda (" },
        .{ .bytes = "gx", .out = "Ended zelda" },
        .{ .bytes = "\r", .out = "End mario (" },
        .{ .bytes = "\x1b", .out = "Ended mario" },
        .{ .bytes = " ", .log = "info(browse): session explorer closed" },
        .{ .bytes = "q", .log = "info(input): menu opened" },
        .{ .bytes = "q", .log = "info(input): quit menu opened" },
    }));
    defer r.deinit(gpa);
    try r.expectExit(0);
    try pty.expectCount(r.log_text, "info(app): launched ", 2);
    for ([_]struct { []const u8, usize }{
        .{ "Started mario\n", 1 },
        .{ "Started zelda\n", 1 },
        .{ "Attached to mario (session ", 1 },
        .{ "Attached to zelda (session ", 1 },
        .{ "Detached from mario (session ", 2 },
        .{ "Detached from zelda (session ", 1 },
        .{ "Ended mario (session ", 1 },
        .{ "Ended zelda (session ", 1 },
        .{ "Graphics: ", 1 },
    }) |event| {
        var buf: [64]u8 = undefined;
        try pty.expectCount(r.log_text, try std.mem.print(&buf, "info(messages): {s}", .{event[0]}), event[1]);
    }
    var left = try t.in.list();
    defer left.deinit();
    try testing.expectEqual(1, left.entries.len);
    try testing.expectEqualStrings("outside", left.entries[0].meta.name.?);
}

test "browser: a ROM with running sessions asks: cancel, attach, start another, and choose one of several" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const gpa = testing.allocator;
    var t: Tree = try .init(gpa);
    defer t.deinit(gpa);
    defer t.in.killAll();
    const picture = "info(client): first picture";
    const asks = "info(browse): box: running";
    const detach: [3]Step = .{
        .{ .bytes = " ", .log = picture },
        .{ .bytes = "q", .log = "info(input): menu opened" },
        .{ .bytes = "d", .log = "info(input): quit menu opened" },
    };
    const again: [2]Step = .{
        .{ .bytes = "o", .out = "Detached from mario (session " },
        .{ .bytes = "\r", .log = read_done },
    };

    var r = try t.runWithCore(gpa, &([_]Step{
        open_browser,
        .{ .bytes = "jj", .log = read_done },
        .{ .bytes = "\r", .log = "debug(app): input: \"jj\"" },
    } ++ detach ++ again ++ [_]Step{
        .{ .bytes = "x", .log = asks, .out = "mario is already running" },
        .{ .bytes = "\r", .log = "info(browse): already running: cancel" },
        .{ .bytes = "a", .log = asks },
    } ++ detach ++ again ++ [_]Step{
        .{ .bytes = "s", .log = asks },
        .{ .bytes = "", .out = "Autosave off: this game has another session", .act = act(&t, nextSecond) },
        .{ .bytes = " " },
    } ++ detach[1..].* ++ [_]Step{
        .{ .bytes = "o", .log = "info(messages): Detached from mario" },
        .{ .bytes = "j", .log = read_done },
        .{ .bytes = "\r", .log = "debug(app): input: \"j\"" },
        .{ .bytes = "o", .log = picture },
        .{ .bytes = "k", .log = read_done },
        .{ .bytes = "\r", .log = "debug(app): input: \"k\"" },
        .{ .bytes = "\r", .log = "info(browse): box: switch_game" },
        .{ .bytes = "a", .log = asks, .out = " in 2 sessions" },
        .{ .bytes = "ga", .out = "attached" },
    } ++ detach[0..2].* ++ [_]Step{
        .{ .bytes = "q", .log = "info(input): quit menu opened" },
    }));
    defer r.deinit(gpa);
    try r.expectExit(0);
    try pty.expectCount(r.log_text, "info(app): launched ", 3);
    try pty.expectCount(r.log_text, "info(messages): Attached to ", 2);
    try expectContains(r.out.items, "Sessions of mario");
    var left = try t.in.list();
    defer left.deinit();
    try testing.expectEqual(1, left.entries.len);
    try testing.expect(std.mem.endsWith(u8, left.entries[0].meta.rom, "mario.nes"));
}
