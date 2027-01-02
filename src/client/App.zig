const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const time = @import("../time.zig");
const cli = @import("../cli.zig");
const dirs = @import("../fs/dirs.zig");
const reason = @import("../fs/reason.zig");
const host = @import("../libretro/host.zig");
const keys = @import("../term/keys.zig");
const session = @import("../term/session.zig");
const text = @import("../term/text.zig");
const fs_path = @import("../fs/path.zig");
const working = @import("../fs/cwd.zig");
const layout = @import("../saves/layout.zig");
const catalog = @import("../cores/catalog.zig");
const map = @import("../controls/map.zig");
const log_mod = @import("../log.zig");
const detach = @import("../control/detach.zig");
const Pacer = @import("../play/Pacer.zig");
const Store = @import("../state/Store.zig");
const Audio = @import("../state/audio.zig").Audio;
const command = @import("../control/command.zig");
const pick = @import("../control/pick.zig");
const process = @import("../control/process.zig");
const proto = @import("../control/proto.zig");
const registry = @import("../control/registry.zig");
const rundir = @import("../control/rundir.zig");
const common = @import("../ui/common.zig");
const Renderer = @import("../render/Renderer.zig");
const scale = @import("../render/scale.zig");
const Events = @import("../play/Events.zig");
const GamepadReader = @import("../gamepad/Reader.zig");
const Terminal = @import("../play/Terminal.zig");
const stats_line = @import("../play/stats_line.zig");
const stdio = @import("../play/stdio.zig");
const Stats = @import("../play/Stats.zig");
const Sound = @import("Sound.zig");
const Client = @import("Client.zig");
const Commands = @import("Commands.zig");
const Empty = @import("Empty.zig");
const Farewell = @import("Farewell.zig");
const Gamepads = @import("Gamepads.zig");
const launch = @import("launch.zig");
const Link = @import("Link.zig");
const Panels = @import("Panels.zig");
const Player = @import("Player.zig");
const Remote = @import("Remote.zig");
const Roms = @import("Roms.zig");
const Running = @import("Running.zig");
const SessionsPanel = @import("SessionsPanel.zig");

const log = std.log.scoped(.play);
const app_log = std.log.scoped(.app);
const is_windows = builtin.os.tag == .windows;

const App = @This();

const connect_timeout_s = 5;
const last_words: Io.Duration = .fromMilliseconds(500);
const gone_within: Io.Duration = .fromSeconds(2);
const poll: Io.Duration = .fromMilliseconds(5);

gpa: Allocator,
io: Io,
env: *const std.process.Environ.Map,
opts: *const cli.Options,
face: Face,
logging: launch.Log,
dir: ?Io.Dir,
no_dir: []const u8 = "",
term: *Terminal,
store: *Store,
diag: *host.Diagnostic,
clock: time.Clock,
empty: Empty,
panels: Panels,
player: Player,
gamepads: Gamepads = .{},
roms: ?*Roms = null,
shown: ?Shown = null,
next: ?Next = null,
audio_level: ?Audio = null,
look: scale.Look,
to_play: ?ToPlay = null,
next_log: i96,
graphics: ?Renderer.Method = null,

const Face = struct {
    overlay: bool,
    audio: bool,
    keyboard: cli.Keyboard,
    tuning: *const cli.Tuning,
};

const Next = union(enum) {
    launch: Roms.Launch,
    attach: SessionsPanel.Target,

    fn free(n: *Next, gpa: Allocator) void {
        switch (n.*) {
            .launch => |l| l.free(gpa),
            .attach => |*t| t.deinit(),
        }
    }
};

const ToPlay = struct {
    arena: Allocator,
    game: launch.Game,
    cwd: []const u8,
    core_path: []const u8,
    duration_ns: ?i96,
    failed: []const u8 = "",

    fn saved(p: *const ToPlay) Running.Rom {
        return .{ .path = p.game.rom, .core = p.game.core, .save_dir = p.game.saves.dir, .cwd = p.cwd };
    }
};

const Shown = struct {
    arena: ?std.heap.ArenaAllocator = null,
    meta: registry.Metadata,
    held: detach.Held = .{},
    client: Client,
    leaving: ?Farewell = null,
    duration_ns: ?i96 = null,
    end_at: ?i96 = null,
    started_at: i96,
    over_at: ?i96 = null,
    last_frame: u64 = 0,
    introduced: bool = false,
    by_command: bool = false,

    fn id(s: *const Shown) registry.Id {
        return s.meta.id[0..registry.id_len].*;
    }
};

const Closed = union(enum) {
    ended: Link.End,
    as_asked,
    terminal_gone,
    detached,
    others_stay: u32,
    still_saving,
    stopped,
    told_to_stop,
    unanswered,
    not_started,

    fn sessionIsOver(c: Closed) bool {
        return switch (c) {
            .as_asked, .stopped => true,
            .ended => |end| end == .exit or end == .lost,
            else => false,
        };
    }
};

pub fn attach(gpa: Allocator, io: Io, env: *const std.process.Environ.Map, opts: *const cli.Options, log_dir: ?[]const u8, stderr: *Io.Writer, diag: *host.Diagnostic) !u8 {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var dir = try openRuntimeDir(arena, io, env, stderr) orelse return 1;
    defer dir.deinit(arena, io);
    const running = try registry.list(arena, io, dir.dir);
    const entry = try pick.one(arena, running.entries, opts.attach.session, "session", stderr) orelse return 1;

    const o = &opts.attach;
    const logging: launch.Log = .{ .dir = log_dir };
    const face: Face = .{ .overlay = o.overlay, .audio = o.audio, .keyboard = o.keyboard, .tuning = &o.tuning };
    const last: Last = if (entry.meta.protocol != proto.version)
        .{ .told = try told(arena, io, .{ .ended = .other_protocol }, &entry.meta, logging) }
    else last: {
        var term: Terminal = undefined;
        try term.enter(arena, io, env, terminalOptions(opts, face, "attach"), diag);
        defer term.leave();
        var store: Store = .open(gpa, io, env);
        defer closeStore(&store);
        var a: App = undefined;
        try a.init(gpa, io, env, opts, face, logging, .{ .ok = dir.dir }, &term, &store, null, diag);
        defer a.deinit();
        try a.show(null, entry.meta, .{});
        break :last try a.runToEnd(arena);
    };
    return last.finish(gpa, io, dir.dir, stderr);
}

pub fn play(gpa: Allocator, io: Io, env: *const std.process.Environ.Map, opts: *const cli.Options, logging: launch.Log, stdout: *Io.Writer, stderr: *Io.Writer, diag: *host.Diagnostic) !u8 {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var dir = try openRuntimeDir(arena, io, env, stderr) orelse return 1;
    defer dir.deinit(arena, io);
    const o = &opts.play;
    const cwd = try working.logicalWorkingDir(arena, io, env);
    var saves = o.tuning.saves;
    saves.dir = try layout.saveDir(arena, saves.dir, env);

    const face: Face = .{ .overlay = o.overlay, .audio = o.audio, .keyboard = o.keyboard, .tuning = &o.tuning };
    const last: Last = last: {
        var term: Terminal = undefined;
        try term.enter(arena, io, env, terminalOptions(opts, face, "play"), diag);
        defer term.leave();
        try term.armWatchdog(diag);
        var store: Store = .open(gpa, io, env);
        defer closeStore(&store);
        var a: App = undefined;
        try a.init(gpa, io, env, opts, face, logging, .{ .ok = dir.dir }, &term, &store, null, diag);
        defer a.deinit();
        a.to_play = .{
            .arena = arena,
            .game = .{
                .rom = o.rom,
                .core = o.core,
                .kind = .play,
                .speed = o.tuning.speed,
                .paused = o.paused,
                .state = o.state,
                .options = o.options(),
                .system_dir = o.system_dir,
                .save_dir = o.save_dir,
                .saves = saves,
            },
            .cwd = cwd,
            .core_path = try fs_path.join(arena, cwd, o.core_path, builtin.os.tag),
            .duration_ns = if (o.duration_s) |d| @trunc(d * std.time.ns_per_s) else null,
        };
        if (try a.playOrAsk()) |_| break :last a.notShown();
        break :last try a.runToEnd(arena);
    };
    if (last.summary) |*s| {
        var lines = std.mem.tokenizeScalar(u8, s.message(), '\n');
        while (lines.next()) |line| log.info("summary: {s}", .{line});
        try stdout.writeAll(s.message());
    }
    return last.finish(gpa, io, dir.dir, stderr);
}

pub fn remoo(gpa: Allocator, io: Io, env: *const std.process.Environ.Map, opts: *const cli.Options, cores_path: ?[]const u8, logging: launch.Log, stderr: *Io.Writer, diag: *host.Diagnostic) !u8 {
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const b = &opts.browse;
    const runtime: Runtime = switch (try rundir.open(arena, io, dirs.envFromProcess(env))) {
        .ok => |d| .{ .ok = d.dir },
        .err => |f| .{ .none = try arena.print("{f}", .{f}) },
    };
    defer if (runtime == .ok) runtime.ok.close(io);
    if (runtime == .none) log.err("no runtime directory: {s}", .{runtime.none});
    const cwd = try working.logicalWorkingDir(arena, io, env);
    var store: Store = .open(gpa, io, env);
    var store_open = true;
    defer if (store_open) closeStore(&store);
    const last_rom: ?Roms.OpenLast = if (b.open_last) try Roms.openLast(arena, io, store.state.last_rom, b.core.len > 0) else null;
    const roms_dir: ?[]const u8 = if (b.roms_dir) |d| try fs_path.join(arena, cwd, d, builtin.os.tag) else null;
    const first: ?Roms.StartDir = if (last_rom) |l|
        .{ .path = l.dir, .what = .last_rom }
    else if (store.state.dir) |d|
        .{ .path = try arena.dupe(u8, d.path), .what = .saved }
    else if (roms_dir) |d|
        .{ .path = d, .what = .roms_dir }
    else
        null;
    var roms: Roms = .init(gpa, io, .{
        .env = env,
        .store = &store,
        .browser = .{ .home = dirs.homeDir(builtin.os.tag, dirs.envFromProcess(env)), .leader = b.tuning.keys.leader, .roms_dir = roms_dir },
        .core = b.core,
        .cores_path = cores_path,
        .buildbot_url = b.buildbot_url,
        .first = first,
        .cwd = cwd,
    });

    const last = shownWithRoms(gpa, arena, io, env, opts, logging, runtime, &store, &roms, last_rom, diag) catch |err| {
        if (!roms.reader.pending()) {
            roms.deinit();
            return err;
        }
        const msg = if (diag.len > 0) diag.message() else @errorName(err);
        log.err("remoo failed: {s}; a directory read is still running: exiting without waiting for it", .{msg});
        try stderr.print("remoo: {s}\n", .{msg});
        exitNow(&roms, stderr, 1);
    };
    closeStore(&store);
    store_open = false;
    const code = if (runtime == .ok) try last.finish(gpa, io, runtime.ok, stderr) else 0;
    if (roms.reader.pending()) {
        log.info("a directory read is still running; exiting without waiting for it", .{});
        exitNow(&roms, stderr, code);
    }
    roms.deinit();
    return code;
}

fn exitNow(roms: *Roms, stderr: *Io.Writer, code: u8) noreturn {
    roms.stopInstalling();
    stderr.flush() catch {};
    log_mod.deinit();
    session.reraiseTermination();
    std.process.exit(code);
}

fn shownWithRoms(
    gpa: Allocator,
    arena: Allocator,
    io: Io,
    env: *const std.process.Environ.Map,
    opts: *const cli.Options,
    logging: launch.Log,
    runtime: Runtime,
    store: *Store,
    roms: *Roms,
    last_rom: ?Roms.OpenLast,
    diag: *host.Diagnostic,
) !Last {
    const b = &opts.browse;
    const face: Face = .{ .overlay = b.overlay, .audio = b.audio, .keyboard = b.keyboard, .tuning = &b.tuning };
    var term: Terminal = undefined;
    try term.enter(arena, io, env, terminalOptions(opts, face, "remoo"), diag);
    defer term.leave();
    try term.armWatchdog(diag);
    var a: App = undefined;
    try a.init(gpa, io, env, opts, face, logging, runtime, &term, store, roms, diag);
    defer a.deinit();
    a.player.end();
    if (last_rom) |l| {
        const now = a.clock.now();
        if (l.launch) try roms.launchAtStart(l, now) else {
            try a.player.say(.warning, "{s}", .{l.notice}, now);
            try a.player.openRoms(null, now);
        }
    }
    return a.runToEnd(arena);
}

const Runtime = union(enum) { ok: Io.Dir, none: []const u8 };

const Summary = text.Message(512);

const Told = struct {
    code: u8 = 0,
    text: []const u8 = "",

    fn line(t: *const Told) []const u8 {
        return std.mem.trim(u8, if (std.mem.startsWith(u8, t.text, prefix)) t.text[prefix.len..] else t.text, "\n");
    }

    const prefix = "remoo: ";
};

const Last = struct {
    told: Told,
    summary: ?Summary = null,
    over: ?registry.Id = null,

    fn finish(l: *const Last, gpa: Allocator, io: Io, dir: Io.Dir, stderr: *Io.Writer) !u8 {
        if (l.over) |id| waitUntilGone(gpa, io, dir, id);
        try stderr.writeAll(l.told.text);
        return l.told.code;
    }
};

fn init(
    a: *App,
    gpa: Allocator,
    io: Io,
    env: *const std.process.Environ.Map,
    opts: *const cli.Options,
    face: Face,
    logging: launch.Log,
    runtime: Runtime,
    term: *Terminal,
    store: *Store,
    roms: ?*Roms,
    diag: *host.Diagnostic,
) Allocator.Error!void {
    const clock = time.awake(io);
    const window = term.window();
    const basic_color = term.choice.backend == .ascii and term.choice.ascii_color == .none;
    a.* = .{
        .gpa = gpa,
        .io = io,
        .env = env,
        .opts = opts,
        .face = face,
        .logging = logging,
        .dir = if (runtime == .ok) runtime.ok else null,
        .no_dir = if (runtime == .none) runtime.none else "",
        .term = term,
        .store = store,
        .diag = diag,
        .clock = clock,
        .empty = .init(gpa, .{ .window = window, .basic_color = basic_color, .layout = opts.status_line.game, .icons = term.icons, .browser = roms != null }),
        .panels = undefined,
        .player = undefined,
        .roms = roms,
        .look = opts.look,
        .next_log = clock.now(),
    };
    const reserved = face.tuning.keys;
    const dirs_env = dirs.envFromProcess(env);
    a.panels.init(gpa, io, dirs_env, opts.controls, reserved, .{
        .cols = window.cols,
        .rows = window.rows,
        .basic_color = basic_color,
        .layout = opts.status_line.browser,
        .icons = term.icons,
    });
    if (roms) |r| a.panels.showRoms(r);
    a.player = .init(.{ .path = term.path, .keys = reserved, .browser = roms != null, .background_pads = opts.gamepad.accept_background_input }, &a.panels, .init(gpa, .init(gpa, io, dirs_env), opts), .init(gpa, io, dirs_env), dirs_env);
    errdefer a.deinit();
    if (opts.startup_notice.len > 0) try a.player.say(.warning, "{s}", .{opts.startup_notice}, clock.now());
    a.gamepads = try .start(gpa, io, .{
        .config = opts.gamepad,
        .source = .fromEnv(env.get(GamepadReader.Source.env_name)),
        .config_dir = if (opts.controls.path) |p| Io.Dir.path.dirname(p) orelse "." else null,
        .waker = term.events.gamepadWaker(),
    });
}

fn deinit(a: *App) void {
    a.gamepads.stop();
    if (a.next) |*n| n.free(a.gpa);
    if (a.shown != null) a.unshow();
    a.player.deinit();
    a.panels.deinit();
    a.empty.deinit();
    a.* = undefined;
}

fn openRuntimeDir(arena: Allocator, io: Io, env: *const std.process.Environ.Map, stderr: *Io.Writer) !?rundir.RunDir {
    switch (try rundir.open(arena, io, dirs.envFromProcess(env))) {
        .ok => |d| return d,
        .err => |f| {
            log.err("no runtime directory: {f}", .{f});
            try stderr.print("remoo: {f}\n", .{f});
            return null;
        },
    }
}

fn terminalOptions(opts: *const cli.Options, face: Face, what: []const u8) Terminal.Options {
    return .{ .renderer = opts.video_renderer, .renderer_flag = opts.renderer_flag, .icons = opts.status_line.icons, .keyboard = face.keyboard, .what = what };
}

fn closeStore(store: *Store) void {
    store.flush();
    store.deinit();
}

fn told(arena: Allocator, io: Io, closed: Closed, meta: *const registry.Metadata, logging: launch.Log) !Told {
    const said = try toldOf(arena, io, closed, meta, logging);
    if (said.text.len == 0) return said;
    if (said.code == 0) log.info("{s}", .{said.line()}) else log.err("{s}", .{said.line()});
    return said;
}

fn toldOf(arena: Allocator, io: Io, closed: Closed, meta: *const registry.Metadata, logging: launch.Log) !Told {
    const which: pick.Title = .{ .meta = meta };
    return switch (closed) {
        .ended => |end| ended: {
            const ending: Ending = .{ .meta = meta, .end = end, .log_path = try logging.ofSession(arena, io, meta.pid) };
            break :ended .{ .code = ending.code(), .text = try arena.print("remoo: {f}\n", .{ending}) };
        },
        .as_asked, .terminal_gone, .not_started => .{},
        .detached => .{ .text = try arena.print("remoo: Detached from {f}\n", .{which}) },
        .others_stay => |n| .{ .text = try arena.print("remoo: Left {f}, clients: {d}\n", .{ which, n }) },
        .still_saving => .{ .text = try arena.print("remoo: {f} is still saving\n", .{which}) },
        .stopped => .{ .code = 1, .text = try arena.print("remoo: {f}: unresponsive, stopped\n", .{which}) },
        .told_to_stop => .{ .code = 1, .text = try arena.print("remoo: {f}: unresponsive, stopping\n", .{which}) },
        .unanswered => .{ .code = 1, .text = try arena.print("remoo: {f}: unresponsive, may still be running\n", .{which}) },
    };
}

fn waitUntilGone(gpa: Allocator, io: Io, dir: Io.Dir, id: registry.Id) void {
    const give_up = Io.Clock.awake.now(io).addDuration(gone_within);
    while (registry.isLive(gpa, io, dir, id, .zero) catch |err| err == error.RegistryBusy) {
        if (Io.Clock.awake.now(io).nanoseconds >= give_up.nanoseconds) return log.warn("session {s} still has its entry", .{id});
        io.sleep(poll, .awake) catch return;
    }
}

fn show(a: *App, arena: ?std.heap.ArenaAllocator, meta: registry.Metadata, held: detach.Held) !void {
    const t = a.face.tuning;
    const level = a.audio_level orelse a.store.startAudio(t.volume);
    var h = held;
    errdefer h.letGo(a.io);
    const client = Client.open(a.gpa, a.io, &meta, a.clock, .{
        .can_play = a.player.modes.hasControls(),
        .timeout = .fromSeconds(connect_timeout_s),
        .choice = a.term.choice,
        .output = .{ .writeFn = writeTerminal },
        .present_fps = t.present_fps,
        .picture = .{
            .dir = a.dir.?,
            .detailed_stats = a.face.overlay,
            .window = a.term.window(),
            .layout = a.opts.status_line.game,
            .icons = a.term.icons,
            .look = a.look,
        },
        .sound = .{
            .on = a.face.audio,
            .buffer_ms = t.audio_buffer_ms,
            .period_ms = t.audio_period_ms,
            .volume_step = t.volume_step,
            .volume = level.volume_pct,
            .muted = level.muted,
        },
    }) catch |err| {
        a.diag.set("cannot show the session: {s}", .{reason.of(err)});
        return err;
    };
    a.shown = .{ .arena = arena, .meta = meta, .held = held, .client = client, .started_at = a.clock.now() };
    a.next_log = a.clock.now();
    a.panels.sessions.list.here = a.shown.?.id();
    a.player.begin();
}

fn unshow(a: *App) void {
    const s = &a.shown.?;
    s.client.deinit();
    s.held.letGo(a.io);
    if (s.arena) |*arena| arena.deinit();
    a.shown = null;
    a.panels.sessions.list.here = null;
}

fn writeTerminal(_: ?*anyopaque, bytes: []const u8) error{WriteFailed}!void {
    return session.writeOut(bytes);
}

fn runToEnd(a: *App, arena: Allocator) !Last {
    const closed = a.run() catch |err| closed: {
        if (!session.endRequested()) return err;
        log.info("{t}: the terminal is gone, or a termination signal came", .{err});
        break :closed .terminal_gone;
    };
    const s = if (a.shown) |*s| s else return a.notShown();
    if (closed == .terminal_gone) a.leaveAtOnce(s);
    const joined = s.client.remote.joined;
    return .{
        .told = if (!joined and s.held.pid != null and closed != .ended) .{} else try told(arena, a.io, closed, &s.meta, a.logOf(s)),
        .summary = a.summary(closed),
        .over = if (closed.sessionIsOver() or !joined and s.held.pid != null) s.id() else null,
    };
}

fn notShown(a: *const App) Last {
    const failed = if (a.to_play) |*p| p.failed else "";
    return .{ .told = .{ .code = @intFromBool(failed.len > 0), .text = failed } };
}

fn playOrAsk(a: *App) !?Closed {
    const p = &a.to_play.?;
    const found: Running = try .find(p.arena, a.io, a.dir.?, p.saved(), null);
    if (found.sessions.len == 0) return a.startPlaying();
    a.player.end();
    a.player.askRunning(Io.Dir.path.stem(p.game.rom), found.sessions.len);
    return null;
}

fn startPlaying(a: *App) !?Closed {
    const p = &a.to_play.?;
    var said: Io.Writer.Allocating = .init(p.arena);
    const started = try launch.start(p.arena, a.io, .{}, p.game, a.logging, p.cwd, a.dir.?, &said.writer) orelse {
        log.err("the session didn't start: {s}", .{std.mem.trimEnd(u8, said.written(), "\n")});
        try said.writer.print("remoo: the core was {s}\n", .{catalog.coreOfPath(p.core_path)});
        p.failed = said.written();
        return .not_started;
    };
    a.store.launched(null, started.meta.rom, p.core_path, a.clock.now());
    try a.show(null, started.meta, started.held);
    a.playing();
    return null;
}

fn playing(a: *App) void {
    const p = a.to_play orelse return;
    a.shown.?.duration_ns = p.duration_ns;
    a.to_play = null;
}

fn answerRunning(a: *App, answer: common.Running, now: i96) !?Closed {
    const p = &a.to_play.?;
    switch (answer) {
        .cancel => return .as_asked,
        .another => return a.startPlaying(),
        .attach => {
            const found: Running = try .find(p.arena, a.io, a.dir.?, p.saved(), null);
            switch (found.sessions.len) {
                0 => return a.startPlaying(),
                1 => {
                    const ignored = p.game.state != null;
                    try a.attachTo(try .of(a.gpa, &found.sessions[0]));
                    if (ignored) try a.player.say(.warning, "Already running, so --state wasn't loaded", .{}, now);
                },
                else => try a.player.chooseSession(found.place, now),
            }
            return null;
        },
    }
}

fn asksAgain(a: *const App) bool {
    return a.to_play != null and a.shown == null and !a.player.modes.asksRunning() and !a.panels.isOpen();
}

fn isStranded(a: *const App) bool {
    return a.shown == null and a.roms == null and a.to_play == null and
        !a.player.palette.is_open and !a.player.commands.willAttach() and !a.panels.isOpen();
}

fn run(a: *App) !Closed {
    while (true) {
        const closed = try a.turn() orelse continue;
        if (closed == .terminal_gone or !try a.goesOn(closed)) return closed;
    }
}

fn logOf(a: *const App, s: *const Shown) launch.Log {
    return if (s.held.pid != null) a.logging else .{ .dir = a.logging.dir };
}

fn goesOn(a: *App, closed: Closed) !bool {
    const s = if (a.shown) |*s| s else return false;
    const how: ?Player.Leave = if (s.leaving) |l| l.how else null;
    if (a.next == null and (how == .quit or a.roms == null and !a.player.commands.willAttach())) {
        if (a.player.commands.doing) |known| log.info("command {d} done: {t}", .{ known.entry, closed });
        return false;
    }

    var arena_state: std.heap.ArenaAllocator = .init(a.gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const said = try toldOf(arena, a.io, closed, &s.meta, a.logOf(s));
    const id = s.id();
    const pid = s.held.pid;
    const meta = try s.meta.dupe(arena);
    a.unshow();
    a.player.end();
    if (a.roms) |roms| try roms.unloaded();
    a.empty.stale = true;
    if (closed.sessionIsOver()) {
        waitUntilGone(a.gpa, a.io, a.dir.?, id);
        if (pid) |p| detach.waitForExit(a.io, p, gone_within);
    } else if (pid != null) a.logging.nth += 1;
    const now = a.clock.now();
    const line = if (said.text.len > 0) said.line() else try arena.print("Ended {f}", .{pick.Title{ .meta = &meta }});
    const by_command = a.player.commands.doing != null;
    if (by_command and a.next == null) {
        a.panels.closeMessages();
        try a.player.conclude(null, said.code == 0, line, &meta, now);
    } else if (!by_command or said.code != 0) try a.player.say(if (said.code == 0) .result else .err, "{s}", .{line}, now);
    const next = a.next orelse return true;
    a.next = null;
    switch (next) {
        .launch => |l| try a.launchRom(l),
        .attach => |t| try a.attachTo(t),
    }
    return true;
}

fn perform(a: *App, order: Commands.Order, now: i96) !?Closed {
    switch (order) {
        .attach => |t| return a.switchTo(t, .detach),
        .detach => return a.startLeaving(.detach, now),
        .kill => |k| return a.startLeaving(if (k.force) .end_for_all else .end, now),
        .look => |change| {
            a.setLook(change);
            try a.tellLook(change, now);
        },
        .tell_look => |part| try a.tellLook(part, now),
    }
    return null;
}

fn setLook(a: *App, change: scale.Change) void {
    a.look = a.look.with(change);
    if (a.shown) |*s| s.client.picture.viewer.setLook(a.look);
    if (a.panels.cover()) a.panels.redrawAll();
}

fn tellLook(a: *App, part: scale.Part, now: i96) !void {
    const told_look: scale.Told = if (a.shown) |*s| s.client.picture.told(part) else .{ .part = part, .look = a.look };
    var buf: [256]u8 = undefined;
    try a.player.conclude(a.remote(), true, try std.mem.print(&buf, "{f}", .{told_look}), null, now);
}

fn switchTo(a: *App, t: SessionsPanel.Target, how: Player.Leave) !?Closed {
    if (a.shown == null) {
        try a.attachTo(t);
        return null;
    }
    a.next = .{ .attach = t };
    return a.startLeaving(how, a.clock.now());
}

fn attachRunning(a: *App, l: Roms.Launch) !?Closed {
    var arena_state: std.heap.ArenaAllocator = .init(a.gpa);
    defer arena_state.deinit();
    const found = a.runningWith(arena_state.allocator(), &l) catch |err| {
        l.free(a.gpa);
        return err;
    };
    if (found.sessions.len == 0) return a.launchOver(l);
    defer l.free(a.gpa);
    if (found.sessions.len > 1) {
        try a.player.chooseSession(found.place, a.clock.now());
        return null;
    }
    const t: SessionsPanel.Target = try .of(a.gpa, &found.sessions[0]);
    if (a.shown == null) {
        try a.attachTo(t);
        return null;
    }
    a.next = .{ .attach = t };
    return a.startLeaving(.quit, a.clock.now());
}

fn runningWith(a: *App, arena: Allocator, l: *const Roms.Launch) !Running {
    const b = &a.opts.browse;
    return .find(arena, a.io, a.dir.?, .{
        .path = l.rom,
        .core = if (b.core.len > 0) b.core else l.core,
        .save_dir = try layout.saveDir(arena, b.tuning.saves.dir, a.env),
        .cwd = a.roms.?.cfg.cwd,
    }, if (a.shown) |*s| s.id() else null);
}

fn asked(a: *App, l: Roms.Launch) !bool {
    if (l.beside_others or a.dir == null) return false;
    var arena_state: std.heap.ArenaAllocator = .init(a.gpa);
    defer arena_state.deinit();
    const found = a.runningWith(arena_state.allocator(), &l) catch |err| {
        l.free(a.gpa);
        return err;
    };
    if (found.sessions.len == 0) return false;
    try a.roms.?.askRunning(l, found.sessions.len, a.clock.now());
    a.panels.redrawAll();
    return true;
}

fn attachTo(a: *App, t: SessionsPanel.Target) !void {
    var target = t;
    a.show(target.arena, target.meta, .{}) catch |err| {
        target.deinit();
        if (err == error.OutOfMemory or a.roms == null) return err;
        defer a.diag.* = .{};
        const now = a.clock.now();
        if (a.player.commands.isSwitching()) return a.player.conclude(null, false, a.diag.message(), null, now);
        return a.player.say(.err, "{s}", .{a.diag.message()}, now);
    };
    if (a.roms) |roms| try roms.launched(target.meta.rom);
    a.playing();
    if (!a.player.commands.isSwitching()) return;
    a.shown.?.by_command = true;
    a.panels.closeMessages();
    const meta = &a.shown.?.meta;
    const said = try a.gpa.print("Attached to {f}", .{pick.Title{ .meta = meta }});
    defer a.gpa.free(said);
    try a.player.conclude(a.remote(), true, said, meta, a.clock.now());
}

fn launchOver(a: *App, l: Roms.Launch) !?Closed {
    if (try a.asked(l)) return null;
    if (a.shown == null) {
        try a.launchRom(l);
        return null;
    }
    a.next = .{ .launch = l };
    app_log.info("stopping {f}", .{text.escaped(a.shown.?.meta.rom)});
    return a.startLeaving(.quit, a.clock.now());
}

fn launchFailed(a: *App, l: *const Roms.Launch, why: []const u8) Allocator.Error!void {
    const now = a.clock.now();
    try a.roms.?.launchFailed(l, why, now);
    try a.player.hearRoms(now);
    a.panels.redrawAll();
}

fn launchRom(a: *App, l: Roms.Launch) !void {
    defer l.free(a.gpa);
    const roms = a.roms.?;
    const dir = a.dir orelse return a.launchFailed(&l, a.no_dir);
    var arena_state: std.heap.ArenaAllocator = .init(a.gpa);
    var kept = false;
    defer if (!kept) arena_state.deinit();
    const arena = arena_state.allocator();
    const b = &a.opts.browse;
    var saves = b.tuning.saves;
    saves.dir = try layout.saveDir(arena, saves.dir, a.env);
    var said: Io.Writer.Allocating = .init(arena);
    const started = launch.start(arena, a.io, .{}, .{
        .rom = l.rom,
        .core = if (b.core.len > 0) b.core else l.core,
        .kind = .browser,
        .speed = b.tuning.speed,
        .saves = saves,
    }, a.logging, roms.cfg.cwd, dir, &said.writer) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return a.launchFailed(&l, @errorName(err)),
    } orelse return a.launchFailed(&l, said.written());

    app_log.info("launched {f} with {f}", .{ text.escaped(l.rom), text.escaped(l.core) });
    a.show(arena_state, started.meta, started.held) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        defer a.diag.* = .{};
        return a.launchFailed(&l, a.diag.message());
    };
    kept = true;
    try roms.launched(l.rom);
    const rom_dir = if (fs_path.parent(l.rom, builtin.os.tag)) |p| p.dir else null;
    const core = try fs_path.join(a.gpa, roms.cfg.cwd, l.core, builtin.os.tag);
    defer a.gpa.free(core);
    a.store.launched(rom_dir, l.rom, core, a.clock.now());
}

fn turn(a: *App) !?Closed {
    if (session.terminationRequested()) {
        log.info("termination signal; quitting", .{});
        return .terminal_gone;
    }
    if (a.mayLeave()) if (a.roms) |roms| if (roms.takeLaunch()) |l| if (try a.launchOver(l)) |closed| return closed;
    if (a.mayLeave()) if (a.roms) |roms| if (roms.takeAttach()) |l| if (try a.attachRunning(l)) |closed| return closed;
    if (a.mayLeave()) if (a.panels.sessions.takeTarget()) |t| if (try a.switchTo(t, if (a.panels.sessions.only != null) .quit else .detach)) |closed| return closed;
    if (a.asksAgain()) if (try a.playOrAsk()) |closed| return closed;
    if (a.isStranded()) return .as_asked;
    const now = a.clock.now();
    a.store.tick(now);
    if (a.store.takeWarning()) |w| try a.player.say(.warning, "{s}", .{w}, now);
    if (a.shown) |*s| if (try a.follow(s, now)) |closed| return closed;
    while (true) {
        while (a.player.nextEarly(a.remote())) |in| if (try a.key(in, now)) |closed| return closed;
        if (!a.mayLeave() or !a.player.commands.hasOrder()) break;
        const here = if (a.shown) |*s| s.id() else null;
        const order = try a.player.nextOrder(a.remote(), here, now) orelse continue;
        if (try a.perform(order, now)) |closed| return closed;
    }
    try a.drawOrSay(now);
    if (try a.tellGraphics(now)) try a.drawOrSay(now);
    if (a.term.drainPtr()) |d| d.drain(stdio.LogSink{});
    if (a.shown) |*s| a.logStats(s, now);

    const wake = try a.wait() orelse return .terminal_gone;
    if (wake.link) if (a.remote()) |r| r.link.service(a.clock.now());
    if (wake.resized) try a.resize();
    const t = a.clock.now();
    if (try a.feedKeys(wake, t)) |closed| return closed;
    if (try a.feedGamepads(t)) |closed| return closed;
    a.term.afterKeys(&a.player.modes, t, &a.player.fx);
    try a.learnCellPx();
    return a.act(try a.player.tick(a.remote(), t), t);
}

fn mayLeave(a: *const App) bool {
    return if (a.shown) |*s| s.leaving == null else true;
}

fn remote(a: *App) ?*Remote {
    return if (a.shown) |*s| &s.client.remote else null;
}

fn follow(a: *App, s: *Shown, now: i96) !?Closed {
    while (try s.client.next(now)) |e| {
        try a.player.take(&s.client.remote, e, now);
        switch (e) {
            .ready => try a.greet(s, now),
            .status => |st| {
                s.last_frame = st.stats.frame;
                if (s.leaving == null) try a.player.relay(&st, now);
            },
            .exit => |x| {
                s.last_frame = x.frame;
                s.over_at = s.over_at orelse now;
            },
            .reply => |reply| if (try a.answered(s, reply, now)) |closed| return closed,
            .ended => |end| return over(s, end),
            else => {},
        }
    }
    if (s.client.sound.takeStopped()) try a.player.say(.warning, "Audio device not detected", .{}, now);
    introduce(s, now);
    if (try a.durationOver(s, now)) |closed| return closed;
    if (try a.keepWaiting(s, now)) |closed| return closed;
    return null;
}

fn greet(a: *App, s: *const Shown, now: i96) !void {
    if (s.held.pid != null) return a.player.say(.news, "Started {f}", .{pick.Game{ .rom = s.meta.rom }}, now);
    if (!s.by_command) try a.player.say(.news, "Attached to {f}", .{pick.Title{ .meta = &s.meta }}, now);
}

fn tellGraphics(a: *App, now: i96) !bool {
    const s = if (a.shown) |*s| s else return false;
    if (!s.client.drawn) return false;
    const method = s.client.picture.viewer.renderer.method();
    if (std.meta.eql(a.graphics, method)) return false;
    a.graphics = method;
    try a.player.say(.news, "Graphics: {f}", .{method}, now);
    s.client.picture.viewer.statusChanged();
    return true;
}

fn introduce(s: *Shown, now: i96) void {
    if (s.introduced) return;
    const st = s.client.remote.status orelse return;
    s.introduced = true;
    if (s.duration_ns) |d| s.end_at = now + d;
    log.info("play: core {d:.3} fps, speed {f}, present at most {d:.3} fps{s}", .{
        st.core_fps, SpeedText{ .speed = st.speed.value }, s.client.picture.fps orelse st.core_fps, if (st.paused) ", paused" else "",
    });
}

const SpeedText = struct {
    speed: Pacer.Speed,

    pub fn format(s: SpeedText, w: *Io.Writer) Io.Writer.Error!void {
        switch (s.speed) {
            .max => try w.writeAll("max"),
            .x => |x| try w.print("{d}x", .{x}),
        }
    }
};

fn durationOver(a: *App, s: *Shown, now: i96) !?Closed {
    if (now < s.end_at orelse return null) return null;
    s.end_at = null;
    if (s.leaving != null) return null;
    log.info("--duration reached", .{});
    return a.startLeaving(.quit, now);
}

fn summary(a: *App, closed: Closed) ?Summary {
    const s = &a.shown.?;
    const over_at = s.over_at orelse return null;
    if (closed == .ended and (closed.ended != .exit or closed.ended.exit.reason == .@"error")) return null;
    var out: Summary = .{};
    out.set("{f}", .{SummaryText{
        .frames = s.last_frame,
        .presented = s.client.picture.stats.totals.presented,
        .ns = over_at - s.started_at,
        .sound = &s.client.sound,
    }});
    return out;
}

const SummaryText = struct {
    frames: u64,
    presented: u64,
    ns: i96,
    sound: *const Sound,

    pub fn format(s: SummaryText, w: *Io.Writer) Io.Writer.Error!void {
        var totals: Stats = .init(0);
        totals.totals = .{ .emulated = s.frames, .presented = s.presented };
        try totals.summary(w, s.ns);
        try s.sound.summary(w);
    }
};

fn drawOrSay(a: *App, now: i96) !void {
    a.draw(now) catch |err| {
        a.diag.set("drawing failed: {t}", .{err});
        return err;
    };
}

fn draw(a: *App, now: i96) !void {
    const p = &a.panels;
    if (p.messages_view.takeClip()) |clip| {
        defer p.gpa.free(clip);
        try session.writeOut(clip);
    }
    const covered = p.cover();
    const view = a.player.view();
    const s = if (a.shown) |*s| s else {
        if (covered) return a.drawPanel(.{ .behind = a.empty.behind() });
        p.uncovered = false;
        return if (try a.empty.draw(view)) |bytes| session.writeOut(bytes);
    };
    const picture = &s.client.picture;
    picture.covered = covered;
    if (p.uncovered and !covered) try picture.viewer.resize(a.term.window(), &picture.stats);
    p.uncovered = false;
    try s.client.update(view, &a.player.slots, now);
    if (!covered) return;
    var under = picture.under();
    under.live = view.watching or p.messages_view.is_open;
    under.paused = a.player.paused(a.remote());
    try a.drawPanel(under);
}

fn drawPanel(a: *App, under: Panels.Under) !void {
    if (try a.panels.draw(under, a.player.view(), a.term.window())) |bytes| try session.writeOut(bytes);
}

fn wait(a: *App) !?Events.Wake {
    const now = a.clock.now();
    var deadline = time.earliest(a.player.nextDeadline(now), a.store.deadline());
    if (a.shown) |*s| {
        deadline = time.earliest(deadline, s.client.nextDeadline(now));
        deadline = time.earliest(deadline, a.next_log);
        deadline = time.earliest(deadline, s.end_at);
        if (s.leaving) |*l| deadline = time.earliest(deadline, l.nextDeadline());
    }
    if (!is_windows) deadline = time.earliest(deadline, a.term.decoder.deadline());
    a.gamepads.setActive(a.mayLeave() and a.player.takesPads(a.remote()));
    a.term.events.opts.link = if (a.remote()) |r| &r.link else null;
    try a.term.armWatchdog(a.diag);
    const wake = a.term.events.wait(deadline) catch |err| {
        a.diag.set("waiting for input failed: {t}", .{err});
        return err;
    };
    if (wake.terminate or wake.eof) {
        log.info("{s}; quitting", .{if (wake.terminate) "termination signal" else "terminal input closed"});
        return null;
    }
    return wake;
}

fn resize(a: *App) !void {
    const window = a.term.window();
    a.panels.resize(window.cols, window.rows);
    a.empty.resize(window);
    a.term.askCellPx();
    try a.resizePicture();
}

fn learnCellPx(a: *App) !void {
    const px = a.term.takeCellPx() orelse return;
    const s = if (a.shown) |*s| s else return;
    if (s.client.picture.viewer.learnCellPx(px)) try a.resizePicture();
}

fn resizePicture(a: *App) !void {
    if (a.panels.cover()) return;
    const p = if (a.shown) |*s| &s.client.picture else return;
    p.viewer.resize(a.term.events.winSize(), &p.stats) catch |err| {
        a.diag.set("redrawing after a resize failed: {t}", .{err});
        return err;
    };
}

fn feedKeys(a: *App, wake: Events.Wake, t: i96) !?Closed {
    if (is_windows) {
        for (wake.keys) |in| if (try a.key(in, t)) |closed| return closed;
        return null;
    }
    if (wake.input.len > 0) app_log.debug("input: \"{f}\"", .{std.ascii.hexEscape(wake.input, .lower)});
    var it = a.term.decoder.feed(wake.input, t);
    while (it.next()) |in| if (try a.key(in, t)) |closed| return closed;
    while (a.term.decoder.expire(t)) |in| if (try a.key(in, t)) |closed| return closed;
    return null;
}

fn feedGamepads(a: *App, t: i96) !?Closed {
    while (a.gamepads.next()) |news| {
        const o = switch (news) {
            .connected => |*pad| here: {
                if (pad.port) |n| a.panels.setGamepad(n, pad.identity);
                const mapping = if (a.system()) |s| a.panels.controls.mapping(s) else null;
                try a.player.say(.news, "{f}", .{Gamepads.Notice{ .pad = pad, .what = .connected, .mapping = mapping }}, t);
                break :here try a.player.padConnected(a.remote(), !a.gamepads.scanned, t);
            },
            .disconnected => |*pad| gone: {
                if (pad.port) |n| a.panels.setGamepad(n, null);
                try a.player.say(.news, "{f}", .{Gamepads.Notice{ .pad = pad, .what = .disconnected, .mapping = null }}, t);
                break :gone try a.player.padGone(a.remote(), pad.port, a.gamepads.anyConnected(), t);
            },
            .input => |i| input: {
                if (i.change == .pressed and !a.mayLeave()) continue;
                break :input try a.player.padInput(a.remote(), i.port, i.input, i.change, t);
            },
            .first_scan_done => continue,
            .warning => |*w| {
                try a.player.say(.warning, "{s}", .{w.message()}, t);
                continue;
            },
        };
        if (try a.act(o, t)) |closed| return closed;
    }
    return null;
}

fn system(a: *App) ?map.System {
    const r = a.remote() orelse return null;
    return if (r.status != null) Player.systemOf(r) else null;
}

fn key(a: *App, in: keys.Input, t: i96) !?Closed {
    if (in == .focus) a.player.modes.setFocus(in.focus);
    if (a.shown) |*s| if (s.leaving != null) {
        if (in == .key and in.key.isCtrlC() and in.key.kind == .press) {
            log.info("Ctrl-C: not waiting for the session any longer", .{});
            return a.stopWaiting(s);
        }
        if (a.player.commands.doing == null) return null;
    };
    return a.act(try a.player.handle(a.remote(), in, t), t);
}

fn act(a: *App, o: Player.Outcome, t: i96) !?Closed {
    if (o.recheck_keyboard and !is_windows) a.term.recheckKeyboard(t);
    if (o.running) |answer| return a.answerRunning(answer, t);
    if (o.look) |change| a.setLook(change);
    const s = if (a.shown) |*s| s else return if (o.leave != null) .as_asked else null;
    const v = &s.client.picture.viewer;
    if (o.toggle_stats) v.toggleStats();
    if (o.force_present) v.forcePresent();
    if (o.redraw) v.statusChanged();
    if (o.audio) |cmd| if (s.client.sound.adjust(cmd)) |level| {
        a.audio_level = level;
        a.store.setAudio(level, t);
    };
    if (s.leaving != null) return null;
    return if (o.leave) |how| a.startLeaving(how, t) else null;
}

fn startLeaving(a: *App, how: Player.Leave, now: i96) !?Closed {
    const s = &a.shown.?;
    const r = &s.client.remote;
    const ends_by_kill = how == .end or how == .end_for_all;
    if (!r.joined and !ends_by_kill) {
        s.leaving = .init(how, 0, now);
        return .detached;
    }
    const ticket = r.ask(switch (how) {
        .quit => .{ .leave = .{ .end = true } },
        .detach => .{ .leave = .{ .end = false } },
        .end => .{ .kill = .{} },
        .end_for_all => .{ .kill = .{ .force = true } },
    }) catch |err| switch (err) {
        error.OutOfMemory => |e| return e,
        error.Unsupported => {
            s.leaving = .init(how, 0, now);
            return .detached;
        },
    };
    s.leaving = .init(how, ticket, now);
    return null;
}

fn over(s: *const Shown, end: Link.End) Closed {
    const l = s.leaving orelse return .{ .ended = end };
    if (end == .exit and end.exit.reason != .@"error") return .as_asked;
    return if (l.stopped and end == .lost) .stopped else .{ .ended = end };
}

fn keepWaiting(a: *App, s: *Shown, now: i96) !?Closed {
    const l = if (s.leaving) |*l| l else return null;
    switch (l.due(now)) {
        .nothing => {},
        .show => {
            try a.player.sayAndHold(if (l.stopped) .warning else .news, l.text(), now);
            s.client.picture.viewer.statusChanged();
        },
        .stop => {
            if (l.how == .detach) return .detached;
            if (!mayStop(s)) return .unanswered;
            a.stopSession(s) catch |err| switch (err) {
                error.RegistryBusy => l.tryAgain(now),
                else => return .unanswered,
            };
        },
    }
    return null;
}

fn mayStop(s: *const Shown) bool {
    const l = s.leaving orelse return false;
    if (l.how == .end_for_all) return true;
    const r = &s.client.remote;
    const alone = if (r.status) |st| st.clients <= 1 else false;
    return r.joined and alone;
}

fn stopSession(a: *App, s: *Shown) !void {
    const id = s.id();
    if (!try registry.isLive(a.gpa, a.io, a.dir.?, id, .zero)) return s.leaving.?.tryAgain(a.clock.now());
    log.warn("session {s} doesn't answer; stopping its process, {d}", .{ id, s.meta.pid });
    process.end(s.meta.pid) catch |err| {
        log.warn("cannot stop process {d}: {t}", .{ s.meta.pid, err });
        return err;
    };
    s.leaving.?.stop();
}

fn stopWaiting(a: *App, s: *Shown) Closed {
    const l = s.leaving.?;
    if (l.answered) return .still_saving;
    if (l.how == .detach) return .detached;
    if (l.stopped) return .told_to_stop;
    return if (a.stopIfGraceful(s)) .told_to_stop else .unanswered;
}

fn stopIfGraceful(a: *App, s: *Shown) bool {
    if (!process.ends_gracefully or !mayStop(s)) return false;
    a.stopSession(s) catch return false;
    return true;
}

fn leaveAtOnce(a: *App, s: *Shown) void {
    const r = &s.client.remote;
    if (s.leaving == null) {
        if (!r.joined) return;
        const ticket = r.ask(.{ .leave = .{ .end = true } }) catch return;
        s.leaving = .init(.quit, ticket, a.clock.now());
    }
    const l = &s.leaving.?;
    if (!l.unanswered() or l.how == .detach and r.link.unsent() == 0) return;
    const give_up = a.clock.now() + last_words.nanoseconds;
    while (a.clock.now() < give_up) {
        r.link.service(a.clock.now());
        while (r.next() catch return) |e| switch (e) {
            .ended => return,
            .status => |st| s.last_frame = st.stats.frame,
            .reply => |reply| if (reply.ticket == l.ticket) {
                if (reply.result == .ok and reply.result.ok.leave.ended) s.over_at = a.clock.now();
                return log.info("the session heard that this client leaves", .{});
            },
            else => {},
        };
        a.io.sleep(poll, .awake) catch break;
    }
    if (l.how != .detach) _ = a.stopIfGraceful(s);
}

fn answered(a: *App, s: *Shown, reply: Link.Reply, now: i96) Allocator.Error!?Closed {
    if (s.leaving) |l| if (l.ticket == reply.ticket) switch (reply.result) {
        .ok => |ok| {
            if (ok != .leave or ok.leave.ended) {
                s.leaving.?.answer();
                if (ok == .leave) s.over_at = now;
                return null;
            }
            return if (l.how == .detach) .detached else .{ .others_stay = ok.leave.clients };
        },
        .failed => |f| {
            if (l.how == .quit or l.how == .detach) {
                log.warn("the session refused to let this client leave: {s}", .{f.message});
                return .detached;
            }
            s.leaving = null;
            a.player.modes.dropNotice();
            if (a.player.commands.doing != null) {
                const refused: command.Refused = .{ .meta = &s.meta, .action = &.{ .ask = .{ .kill = .{} } }, .refusal = f };
                const why = try a.gpa.print("{f}", .{refused});
                defer a.gpa.free(why);
                try a.player.conclude(&s.client.remote, false, why, &s.meta, now);
                s.client.picture.viewer.statusChanged();
                return null;
            }
            if (f.known() == .in_use) {
                a.player.askEndForAll(f.viewers orelse 1);
                return null;
            }
        },
    };
    const f = switch (reply.result) {
        .ok => return null,
        .failed => |f| f,
    };
    switch (reply.cmd) {
        .kill, .pause, .@"resume", .step, .set_speed, .reset => {
            const what = switch (reply.cmd) {
                .kill => "end the session",
                .set_speed => "change the speed",
                else => |c| @tagName(c),
            };
            try a.player.say(.err, "Can't {s}: {s}", .{ what, f.message }, now);
        },
        else => log.debug("{t} refused: {s}", .{ reply.cmd, f.message }),
    }
    return null;
}

fn logStats(a: *App, s: *const Shown, now: i96) void {
    if (now < a.next_log) return;
    a.next_log = now + std.time.ns_per_s;
    const st = s.client.stats(now) orelse return;
    var buf: [stats_line.max_len]u8 = undefined;
    log.info("stats: {s}", .{stats_line.format(&buf, st, stats_line.max_len)});
}

const Ending = struct {
    meta: *const registry.Metadata,
    end: Link.End,
    log_path: ?[]const u8 = null,

    fn code(e: Ending) u8 {
        return if (e.end == .exit and e.end.exit.reason != .@"error") 0 else 1;
    }

    fn writeLog(e: Ending, w: *Io.Writer) Io.Writer.Error!void {
        if (e.log_path) |p| try w.print(". Log: {s}", .{p});
    }

    pub fn format(e: Ending, w: *Io.Writer) Io.Writer.Error!void {
        const which: pick.Title = .{ .meta = e.meta };
        switch (e.end) {
            .exit => |x| {
                if (x.reason == .@"error") {
                    try w.print("{f}: failed @ {d}", .{ which, x.frame });
                    return e.writeLog(w);
                }
                try w.print("Ended {f}", .{which});
                const why = switch (x.reason) {
                    .frame_limit => "finished",
                    .kill => "killed",
                    .signal => "signal",
                    .quit => return,
                    .@"error" => unreachable,
                };
                try w.print(": {s} @ {d}", .{ why, x.frame });
            },
            .lost => {
                try w.print("{f}: crashed or killed", .{which});
                try e.writeLog(w);
            },
            .garbled => try w.print("{f}: unavailable, bad reply", .{which}),
            .busy => try w.print("{f}: unavailable, full", .{which}),
            .other_protocol => try w.print("{f}: unavailable, remoo {f}", .{ which, text.escaped(e.meta.remoo) }),
            .unresponsive => try w.print("{f}: unresponsive", .{which}),
            .refused => try w.print("{f}: unavailable, ending", .{which}),
            .cant_connect => |err| switch (err) {
                error.FileNotFound, error.ConnectionRefused => try w.print("{f}: ended", .{which}),
                else => try w.print("{f}: unavailable, {s}", .{ which, reason.of(err) }),
            },
        }
    }
};

const testing = std.testing;
const pty = @import("../testing/pty.zig");
const Deadline = @import("../testing/wait.zig").Deadline;
const Instances = @import("../testing/Instances.zig");
const Attached = @import("../testing/Attached.zig");
const Keys = Attached.Keys;
const first_picture = Attached.first_picture;
const menu_shown = Attached.menu_shown;
const session_menu_shown = Attached.session_menu_shown;
const quiet_kitty = Attached.quiet_kitty;
const sessionMenuThen = Attached.sessionMenuThen;
const info = Attached.info;
const isListed = Attached.isListed;
const waitUntilUnlisted = Attached.waitUntilUnlisted;
const expectRunsOn = Attached.expectRunsOn;
const screenAt = Attached.screenAt;
const TestScreen = @import("../testing/TestScreen.zig");
const testcore = @import("testcore_spec");
const rom = @import("test_options").testcore_rom;

test "how a session's end is told, and the exit code" {
    const meta: registry.Metadata = .{ .id = "abcdef", .name = "bot", .pid = 1, .kind = .run, .protocol = 2, .remoo = "9.1", .rom = "/roms/mario.nes", .core = "", .started = 0, .socket = "" };
    const cases = [_]struct { Link.End, u8, []const u8 }{
        .{ .{ .exit = .{ .reason = .frame_limit, .frame = 600 } }, 0, "Ended mario (session bot): finished @ 600" },
        .{ .{ .exit = .{ .reason = .kill, .frame = 7 } }, 0, "Ended mario (session bot): killed @ 7" },
        .{ .{ .exit = .{ .reason = .signal, .frame = 7 } }, 0, "Ended mario (session bot): signal @ 7" },
        .{ .{ .exit = .{ .reason = .quit, .frame = 7 } }, 0, "Ended mario (session bot)" },
        .{ .{ .exit = .{ .reason = .@"error", .frame = 7 } }, 1, "mario (session bot): failed @ 7" },
        .{ .lost, 1, "mario (session bot): crashed or killed" },
        .{ .garbled, 1, "mario (session bot): unavailable, bad reply" },
        .{ .busy, 1, "mario (session bot): unavailable, full" },
        .{ .other_protocol, 1, "mario (session bot): unavailable, remoo 9.1" },
        .{ .unresponsive, 1, "mario (session bot): unresponsive" },
        .{ .refused, 1, "mario (session bot): unavailable, ending" },
        .{ .{ .cant_connect = error.ConnectionRefused }, 1, "mario (session bot): ended" },
        .{ .{ .cant_connect = error.AccessDenied }, 1, "mario (session bot): unavailable, permission denied" },
    };
    for (cases) |c| {
        const e: Ending = .{ .meta = &meta, .end = c[0] };
        try testing.expectEqual(c[1], e.code());
        var buf: [256]u8 = undefined;
        try testing.expectEqualStrings(c[2], try std.mem.print(&buf, "{f}", .{e}));
    }
}

test "attach: a session that isn't there, and no terminal" {
    var in: Instances = try .init();
    defer in.deinit();
    defer in.killAll();
    try in.expectRun(&.{ "attach", "nope" }, 1, "", "remoo: no session 'nope': none are running\n");
    const id = try in.start(&.{ "--paused", "--rom", rom });
    try in.expectRun(&.{ "attach", "nope" }, 1, "", &("remoo: no session 'nope'; running: ".* ++ id));
    try in.expectRun(&.{ "attach", &id }, 1, "", "remoo: attach needs a terminal on stdin and stdout\n");
}

const Order = struct {
    in: *const Instances,
    args: []const []const u8,

    fn act(c: *const Order) pty.Act {
        return .{ .ctx = c, .func = do };
    }

    fn do(ctx: *const anyopaque) anyerror!void {
        const c: *const Order = @ptrCast(@alignCast(ctx));
        try c.in.expectCommand(c.args, 0, "");
    }
};

const Kill = struct {
    pid: std.c.pid_t,

    fn do(ctx: *const anyopaque) anyerror!void {
        const k: *const Kill = @ptrCast(@alignCast(ctx));
        try testing.expectEqual(0, std.c.kill(k.pid, .KILL));
    }
};

test "attach: a run that reaches its frame limit closes the client with exit 0" {
    if (is_windows) return error.SkipZigTest;
    var in: Instances = try .init();
    defer in.deinit();
    defer in.killAll();
    const id = try in.start(&.{ "--paused", "--frames", "40", "--rom", rom });
    try in.expectCommand(&.{ "step", "1" }, 0, "frame 1");
    const go: Order = .{ .in = &in, .args = &.{"resume"} };
    var a: Attached = try .run(&in, &id, &.{ "--no-audio", "--keyboard", "kitty" }, &.{.{ .bytes = "", .log = first_picture, .act = go.act() }});
    defer a.deinit();
    try a.expectEnd(0, ": finished @ ");
    try in.waitForNone();
}

test "attach: a session that is killed gives exit 1 and a restored terminal" {
    if (is_windows) return error.SkipZigTest;
    var in: Instances = try .init();
    defer in.deinit();
    defer in.killAll();
    const id = try in.start(&.{ "--playable", "--rom", rom });
    const pid = pid: {
        var l = try in.list();
        defer l.deinit();
        break :pid l.entries[0].meta.pid;
    };
    const kill: Kill = .{ .pid = @intCast(pid) };
    var a: Attached = try .run(&in, &id, &.{ "--no-audio", "--keyboard", "kitty" }, &.{.{ .bytes = "", .log = first_picture, .act = .{ .ctx = &kill, .func = Kill.do } }});
    defer a.deinit();
    try a.expectEnd(1, ": crashed or killed");
    const leave = try a.r.leaveAt();
    try pty.expectBetween(a.r.out.items, 0, leave + 8, "\x1b[<u");
}

test "attach: a paused session shows its picture, and closing the client leaves it paused" {
    if (is_windows) return error.SkipZigTest;
    var in: Instances = try .init();
    defer in.deinit();
    defer in.killAll();
    const saves = try savesIn(&in);
    defer testing.allocator.free(saves);
    const id = try in.start(&.{ "--playable", "--paused", "--rom", rom, "--saves.dir", saves });
    try in.expectCommand(&.{ "step", "5" }, 0, "frame 5");
    var a: Attached = try .run(&in, &id, &.{ "--no-audio", "--keyboard", "kitty" }, &.{
        .{ .bytes = "\x1b[32u", .log = first_picture ++ "5, " },
        .{ .bytes = "\x1b[113u", .out = "quit / sessions" },
        .{ .bytes = "\x1b[100u", .out = "end the session" },
    });
    defer a.deinit();
    try a.expectEnd(0, "remoo: Detached from testcore (session ");
    const out = a.r.out.items;
    const from = std.mem.find(u8, out, "\x1b[?1049h").?;
    const to = std.mem.find(u8, out, "pause / resume").?;
    var screen: TestScreen = .init(80, 24);
    try screen.feed(out[from..std.mem.findScalarLast(u8, out[0..to], 0x1b).?]);
    var drawn: usize = 0;
    for (screen.cells[0 .. 80 * 23]) |c| drawn += @intFromBool(c.cp != ' ' or c.bg);
    try testing.expect(drawn > 100);
    try pty.expectBetween(out, from, out.len, "paused");
    try in.expectCommand(&.{"info"}, 0, "paused");
    try in.expectCommand(&.{ "step", "1" }, 0, "frame 6");
}

fn savesIn(in: *const Instances) ![]u8 {
    return Io.Dir.path.join(testing.allocator, &.{ Io.Dir.path.dirname(in.path).?, "saves" });
}

test "attach: detaching and attaching again keep the frame, pause, speed and mode" {
    if (is_windows) return error.SkipZigTest;
    var in: Instances = try .init();
    defer in.deinit();
    defer in.killAll();
    const id = try in.start(&.{ "--playable", "--rom", rom });
    const quiet: []const [:0]const u8 = &.{ "--no-audio", "--keyboard", "kitty" };
    {
        var a: Attached = try .run(&in, &id, quiet, &.{
            .{ .bytes = Keys.typed('+'), .log = first_picture },
            .{ .bytes = Keys.space, .out = "2×" },
            .{ .bytes = Keys.typed('q'), .out = menu_shown },
            .{ .bytes = Keys.typed('d'), .out = session_menu_shown },
        });
        defer a.deinit();
        try a.expectEnd(0, "remoo: Detached from testcore (session ");
    }
    const running = try info(&in, &id);
    try testing.expect(!running.paused);
    try testing.expectEqual(2, running.speed);
    const d: Deadline = .start(testing.io, "the detached session to run on");
    while ((try info(&in, &id)).frame <= running.frame) try d.tick();

    {
        var a: Attached = try .run(&in, &id, quiet, &.{
            .{ .bytes = Keys.esc, .out = "GAME" },
            .{ .bytes = Keys.space, .out = "paused" },
            .{ .bytes = Keys.typed('q'), .out = menu_shown },
            .{ .bytes = Keys.typed('d'), .out = session_menu_shown },
        });
        defer a.deinit();
        try a.expectEnd(0, "remoo: Detached from testcore (session ");
    }
    const stopped = try info(&in, &id);
    try testing.expect(stopped.paused and stopped.frame > running.frame);
    try testing.expectEqual(2, stopped.speed);

    var a: Attached = try .run(&in, &id, quiet, &.{
        .{ .bytes = Keys.typed('i'), .log = first_picture, .out = "TUI" },
        .{ .bytes = Keys.space, .out = "GAME" },
        .{ .bytes = Keys.typed('q'), .out = menu_shown },
        .{ .bytes = Keys.typed('x'), .out = session_menu_shown },
    });
    defer a.deinit();
    try a.r.expectExit(0);
    var buf: [64]u8 = undefined;
    try pty.expectContains(a.r.log_text, try std.mem.print(&buf, first_picture ++ "{d}, ", .{stopped.frame}));
    try in.waitForNone();
}

test "attach: Ctrl-C twice and Space q q end the session with its last client" {
    if (is_windows) return error.SkipZigTest;
    var in: Instances = try .init();
    defer in.deinit();
    defer in.killAll();
    for ([_][]const pty.Step{
        &.{
            .{ .bytes = "\x1b[99;5u", .log = first_picture },
            .{ .bytes = "\x1b[99;5u", .out = "Press Ctrl-C again to quit" },
        },
        &.{
            .{ .bytes = Keys.space, .log = first_picture },
            .{ .bytes = Keys.typed('q'), .out = menu_shown },
            .{ .bytes = Keys.typed('q'), .out = session_menu_shown },
        },
    }) |script| {
        const id = try in.start(&.{ "--playable", "--rom", rom });
        var a: Attached = try .run(&in, &id, &.{ "--no-audio", "--keyboard", "kitty" }, script);
        defer a.deinit();
        try a.r.expectExit(0);
        try in.waitForNone();
        try in.waitForNoFiles();
    }
}

test "attach: each way of leaving ends the attached session only, or none" {
    if (is_windows) return error.SkipZigTest;
    var in: Instances = try .init();
    defer in.deinit();
    defer in.killAll();
    const other = try in.start(&.{ "--playable", "--speed", "1", "--rom", rom });
    const Way = struct {
        name: []const u8,
        script: []const pty.Step,
        exit: union(enum) { code: u8, signal: std.posix.SIG, any },
        ends: bool,
    };
    const ways = [_]Way{
        .{ .name = "q q", .script = &sessionMenuThen(Keys.typed('q')), .exit = .{ .code = 0 }, .ends = true },
        .{ .name = "q x", .script = &sessionMenuThen(Keys.typed('x')), .exit = .{ .code = 0 }, .ends = true },
        .{ .name = "q d", .script = &sessionMenuThen(Keys.typed('d')), .exit = .{ .code = 0 }, .ends = false },
        .{ .name = "SIGTERM", .script = &.{.{ .bytes = "", .log = first_picture, .signal = .TERM }}, .exit = .{ .signal = .TERM }, .ends = true },
        .{ .name = "closed window", .script = &.{.{ .bytes = "", .log = first_picture, .hangup = .with_sighup }}, .exit = .any, .ends = true },
        .{ .name = "closed window, no SIGHUP", .script = &.{.{ .bytes = "", .log = first_picture, .hangup = .without_sighup }}, .exit = .any, .ends = true },
        .{ .name = "SIGKILL", .script = &.{.{ .bytes = "", .log = first_picture, .signal = .KILL }}, .exit = .{ .signal = .KILL }, .ends = false },
    };
    for (ways) |way| {
        errdefer std.debug.print("leaving by {s}\n", .{way.name});
        const id = try in.start(&.{ "--playable", "--speed", "1", "--rom", rom });
        var a: Attached = try .run(&in, &id, quiet_kitty, way.script);
        defer a.deinit();
        switch (way.exit) {
            .code => |code| try a.r.expectExit(code),
            .signal => |sig| try testing.expect(std.posix.W.IFSIGNALED(a.r.status) and std.posix.W.TERMSIG(a.r.status) == sig),
            .any => {},
        }
        if (way.ends) {
            if (way.exit == .code) try testing.expect(!try isListed(&in, &id)) else try waitUntilUnlisted(&in, &id);
        } else try expectRunsOn(&in, &id);
        try expectRunsOn(&in, &other);
    }
    in.killAll();
    try in.waitForNone();
    try in.waitForNoFiles();
}

const SlowEnd = struct {
    in: *const Instances,
    lock: ?Io.File = null,

    fn hold(ctx: *const anyopaque) anyerror!void {
        const s: *SlowEnd = @ptrCast(@alignCast(@constCast(ctx)));
        var dir = try Io.Dir.cwd().openDir(testing.io, s.in.path, .{});
        defer dir.close(testing.io);
        s.lock = try dir.createFile(testing.io, registry.guard_name, .{ .truncate = false, .lock = .exclusive });
    }

    fn release(ctx: *const anyopaque) anyerror!void {
        const s: *SlowEnd = @ptrCast(@alignCast(@constCast(ctx)));
        s.letGo();
    }

    fn letGo(s: *SlowEnd) void {
        if (s.lock) |f| f.close(testing.io);
        s.lock = null;
    }
};

test "attach: a session that is slow to save is waited for; Ctrl-C stops the waiting, not the saving" {
    if (is_windows) return error.SkipZigTest;
    for ([_]bool{ true, false }) |patient| {
        var in: Instances = try .init();
        defer in.deinit();
        defer in.killAll();
        const saves = try Io.Dir.path.join(testing.allocator, &.{ Io.Dir.path.dirname(in.path).?, "saves" });
        defer testing.allocator.free(saves);
        const id = try in.start(&.{ "--playable", "--rom", rom, "--saves.dir", saves });
        var slow: SlowEnd = .{ .in = &in };
        defer slow.letGo();
        const last: pty.Step = if (patient)
            .{ .bytes = "", .out = "Saving", .act = .{ .ctx = &slow, .func = SlowEnd.release } }
        else
            .{ .bytes = "\x1b[99;5u", .out = "Saving" };
        var a: Attached = try .run(&in, &id, quiet_kitty, &.{
            .{ .bytes = Keys.space, .log = first_picture, .act = .{ .ctx = &slow, .func = SlowEnd.hold } },
            .{ .bytes = Keys.typed('q'), .out = menu_shown },
            .{ .bytes = Keys.typed('q'), .out = session_menu_shown },
            last,
        });
        defer a.deinit();
        if (patient) try a.r.expectExit(0) else try a.expectEnd(0, " is still saving");
        slow.letGo();
        if (patient) try in.expectNone() else try in.waitForNone();
        if (patient) try in.expectNoFiles() else try in.waitForNoFiles();
        try in.tmp.dir.access(testing.io, "saves/saves/other/testcore.srm", .{});
        try in.tmp.dir.access(testing.io, "saves/states/other/testcore/resume.state", .{});
    }
}

const Hang = struct {
    in: *const Instances,

    fn do(ctx: *const anyopaque) anyerror!void {
        const h: *const Hang = @ptrCast(@alignCast(ctx));
        try h.in.expectCommand(&.{"resume"}, 0, "");
        const d: Deadline = .start(testing.io, "the core to hang");
        while (true) : (try d.tick()) {
            const session_log = try h.in.tmp.dir.readFileAlloc(testing.io, "remoo.log", testing.allocator, .limited(4 << 20));
            defer testing.allocator.free(session_log);
            if (std.mem.find(u8, session_log, "hanging after 30 frames") != null) return;
        }
    }
};

test "attach: a session whose core is stuck is stopped, however its only client leaves" {
    if (is_windows) return error.SkipZigTest;
    for ([_]enum { menu, impatient, sigterm }{ .menu, .impatient, .sigterm }) |by| {
        var in: Instances = try .init();
        defer in.deinit();
        defer in.killAll();
        const id = try in.start(&.{ "--playable", "--paused", "--rom", rom, "--option", testcore.hang_key ++ "=30" });
        try in.expectCommand(&.{ "step", "1" }, 0, "frame 1");
        const hang: Hang = .{ .in = &in };
        const stuck: pty.Act = .{ .ctx = &hang, .func = Hang.do };
        const menu = [_]pty.Step{
            .{ .bytes = "", .log = first_picture, .act = stuck },
            .{ .bytes = Keys.space },
            .{ .bytes = Keys.typed('q'), .out = menu_shown },
            .{ .bytes = Keys.typed('q'), .out = session_menu_shown },
            .{ .bytes = "\x1b[99;5u", .out = "Waiting for the session" },
        };
        var a: Attached = try .run(&in, &id, quiet_kitty, switch (by) {
            .menu => menu[0..4],
            .impatient => &menu,
            .sigterm => &.{ menu[0], .{ .bytes = "", .signal = .TERM } },
        });
        defer a.deinit();
        switch (by) {
            .menu => try a.expectEnd(1, ": unresponsive, stopped"),
            .impatient => try a.expectEnd(1, ": unresponsive, stopping"),
            .sigterm => {},
        }
        if (by == .menu) try in.expectNoFiles();
        try in.waitForNone();
        try in.waitForNoFiles();
    }
}

test "attach: ending a session that others show asks first; Esc cancels, Enter ends it for all" {
    if (is_windows) return error.SkipZigTest;
    var in: Instances = try .init();
    defer in.deinit();
    defer in.killAll();
    const id = try in.start(&.{ "--playable", "--rom", rom });
    const socket = try in.waitForOne();
    defer testing.allocator.free(socket);
    var other = try @import("../testing/ControlClient.zig").remote(socket);
    defer other.close();
    try other.send("{\"id\":1,\"cmd\":\"join\"}\n");
    const asks = "Other clients: 1. End for all?";
    const again = sessionMenuThen(Keys.typed('x'));
    var a: Attached = try .run(&in, &id, quiet_kitty, &(sessionMenuThen(Keys.typed('x')) ++ [_]pty.Step{
        .{ .bytes = Keys.esc, .out = asks },
        .{ .bytes = Keys.space, .log = "the session goes on" },
        again[1],
        again[2],
        .{ .bytes = "\x1b[13u", .out = asks },
    }));
    defer a.deinit();
    try a.r.expectExit(0);
    try pty.expectContains(a.r.out.items, "2 clients");
    try pty.expectContains(a.r.out.items, "no autosave");
    var heard = false;
    while (other.line() catch null) |l| heard = heard or std.mem.find(u8, l, "\"event\":\"exit\"") != null;
    try testing.expect(heard);
    try in.expectNone();
}

test "attach: a key reaches a playable core, and none reaches a watch-only one" {
    if (is_windows) return error.SkipZigTest;
    const flash = std.fmt.comptimePrint("\x1b[38;2;{d};{d};{d}m", .{ testcore.flash_rgb[0], testcore.flash_rgb[1], testcore.flash_rgb[2] });
    for ([_]bool{ true, false }) |playable| {
        var in: Instances = try .init();
        defer in.deinit();
        defer in.killAll();
        const args: []const []const u8 = &.{ "--speed", "1", "--rom", rom, "--option", testcore.flash_key ++ "=on", "--playable" };
        const id = try in.start(args[0 .. args.len - @intFromBool(!playable)]);
        const leave_by: []const pty.Step = &.{
            .{ .bytes = Keys.a_down, .log = first_picture },
            .{ .bytes = Keys.a_up ++ Keys.space, .out = if (playable) flash else null, .log = if (playable) null else "info(play): stats: " },
            .{ .bytes = Keys.typed('q'), .out = menu_shown },
            .{ .bytes = Keys.typed('d'), .out = session_menu_shown },
        };
        var a: Attached = try .runWith(&in, &id, .{ .extra = quiet_kitty, .env = &.{"COLORTERM=truecolor"} }, leave_by);
        defer a.deinit();
        try a.expectEnd(0, "remoo: Detached from testcore (session ");
        try testing.expectEqual(playable, std.mem.find(u8, a.r.out.items, flash) != null);
        if (!playable) {
            try testing.expect(std.mem.find(u8, a.r.out.items, "watching") != null);
            try testing.expect(std.mem.find(u8, a.r.out.items, "GAME") == null);
            try testing.expect(std.mem.find(u8, a.r.out.items, "save state") == null);
            try testing.expect(!(try info(&in, &id)).paused);
        }
    }
}

test "attach: a panel is drawn over the game's picture, and the picture comes back when it closes" {
    if (is_windows) return error.SkipZigTest;
    var in: Instances = try .init();
    defer in.deinit();
    defer in.killAll();
    const saves = try Io.Dir.path.join(testing.allocator, &.{ Io.Dir.path.dirname(in.path).?, "saves" });
    defer testing.allocator.free(saves);
    const id = try in.start(&.{ "--playable", "--rom", rom, "--saves.dir", saves });
    var a: Attached = try .run(&in, &id, quiet_kitty, &.{
        .{ .bytes = Keys.space, .log = first_picture },
        .{ .bytes = comptime Keys.typed('s') ++ Keys.typed('e') ++ Keys.typed('b') ++ Keys.typed('o'), .out = menu_shown },
        .{ .bytes = "\x1b[13u", .out = "Name: bo" },
        .{ .bytes = Keys.space, .out = "Saved 'bo'" },
        .{ .bytes = Keys.typed('c'), .out = menu_shown },
        .{ .bytes = Keys.space, .out = "CONTROLS" },
        .{ .bytes = Keys.space, .out = "GAME" },
        .{ .bytes = Keys.typed('q'), .out = menu_shown },
        .{ .bytes = Keys.typed('d'), .out = session_menu_shown },
    });
    defer a.deinit();
    try a.expectEnd(0, "remoo: Detached from testcore (session ");
    const out = a.r.out.items;
    const named = std.mem.find(u8, out, "Name: bo").?;
    const status = std.mem.findPos(u8, out, named, "STATES").?;
    const covered = try screenAt(out, std.mem.findPos(u8, out, status, "\x1b[0m").?);
    var buf: [512]u8 = undefined;
    const rect = @import("../ui/panel.zig").panelFor(80, 24).?;
    try testing.expect(std.mem.find(u8, covered.line(&buf, rect.row), "┌─ Save state ─") != null);
    try testing.expect(std.mem.find(u8, covered.line(&buf, 24), " STATES ") != null);
    var around: usize = 0;
    for (1..rect.row) |row| for (1..81) |col| {
        around += @intFromBool(covered.at(@intCast(row), @intCast(col)).cp != ' ');
    };
    try testing.expect(around > 0);

    const after = try screenAt(out, std.mem.findPos(u8, out, std.mem.find(u8, out, "Saved 'bo'").?, "\x1b[0m").?);
    for (1..24) |row| try testing.expect(std.mem.find(u8, after.line(&buf, @intCast(row)), "Name: ") == null);
    try testing.expect(!(try info(&in, &id)).paused);
    try in.tmp.dir.access(testing.io, "saves/states/other/testcore/named/bo.state", .{});
}

const SramCount = struct {
    in: *const Instances,
    id: *const registry.Id,
    want: u32,

    fn act(c: *const SramCount) pty.Act {
        return .{ .ctx = c, .func = do };
    }

    fn do(ctx: *const anyopaque) anyerror!void {
        const c: *const SramCount = @ptrCast(@alignCast(ctx));
        const r = try c.in.run(&.{ "read-ram", c.id, "save_ram", "0", "4", "--json" });
        defer r.deinit();
        const got = try std.json.parseFromSlice(struct { result: struct { data: []const u8 } }, testing.allocator, r.stdout, .{ .ignore_unknown_fields = true });
        defer got.deinit();
        var bytes: [4]u8 = undefined;
        try std.base64.standard.Decoder.decode(&bytes, got.value.result.data);
        try testing.expectEqual(c.want, testcore.sramFrames(&bytes));
    }
};

test "attach: SRAM is exported, changed and imported from the menus; Esc at each prompt changes nothing" {
    if (is_windows) return error.SkipZigTest;
    var in: Instances = try .init();
    defer in.deinit();
    defer in.killAll();
    const saves = try savesIn(&in);
    defer testing.allocator.free(saves);
    const id = try in.start(&.{ "--playable", "--paused", "--rom", rom, "--saves.dir", saves });
    try in.expectCommand(&.{ "step", "5" }, 0, "frame 5");
    const change: Order = .{ .in = &in, .args = &.{ "step", "3" } };
    const exported: SramCount = .{ .in = &in, .id = &id, .want = 5 };
    const changed: SramCount = .{ .in = &in, .id = &id, .want = 8 };
    const imported: SramCount = .{ .in = &in, .id = &id, .want = 6 };
    const enter = "\x1b[13u";
    const name = "\x1b[119;5u" ++ comptime (Keys.typed('c') ++ Keys.typed('o') ++ Keys.typed('p') ++ Keys.typed('y'));
    var a: Attached = try .run(&in, &id, quiet_kitty, &.{
        .{ .bytes = Keys.space ++ comptime Keys.typed('s'), .log = first_picture ++ "5, " },
        .{ .bytes = Keys.typed('s'), .out = "export SRAM" },
        .{ .bytes = Keys.esc, .out = "Enter: export" },
        .{ .bytes = Keys.space ++ comptime Keys.typed('s'), .out = "GAME", .act = exported.act() },
        .{ .bytes = Keys.typed('s'), .out = "export SRAM" },
        .{ .bytes = name ++ enter, .out = "Enter: export" },
        .{ .bytes = Keys.space ++ comptime Keys.typed('s'), .out = "Exported SRAM to copy", .act = change.act() },
        .{ .bytes = Keys.typed('s'), .out = "export SRAM" },
        .{ .bytes = name ++ enter, .out = "Enter: export" },
        .{ .bytes = Keys.esc, .out = "Replace copy?" },
        .{ .bytes = Keys.esc, .out = "Enter: export" },
        .{ .bytes = Keys.space ++ comptime Keys.typed('l'), .out = "GAME" },
        .{ .bytes = Keys.typed('s'), .out = "import SRAM" },
        .{ .bytes = name ++ enter, .out = "Enter: import" },
        .{ .bytes = Keys.esc, .out = "Import copy and reset the game?", .act = changed.act() },
        .{ .bytes = enter, .out = "Enter: import", .act = changed.act() },
        .{ .bytes = enter, .out = "Import copy and reset the game?" },
        .{ .bytes = Keys.space, .out = "Imported SRAM from copy and reset" },
        .{ .bytes = Keys.typed('q'), .out = menu_shown },
        .{ .bytes = Keys.typed('d'), .out = session_menu_shown },
    });
    defer a.deinit();
    try a.expectEnd(0, "remoo: Detached from testcore (session ");
    try SramCount.do(&imported);
    const file = try in.tmp.dir.readFileAlloc(testing.io, "saves/saves/other/copy", testing.allocator, .limited(1 << 20));
    defer testing.allocator.free(file);
    try testing.expectEqual(5, testcore.sramFrames(file));
}

test "attach: with sound it plays the session's, or says why there is none" {
    if (is_windows) return error.SkipZigTest;
    var in: Instances = try .init();
    defer in.deinit();
    defer in.killAll();
    const id = try in.start(&.{ "--playable", "--paused", "--frames", "90", "--rom", rom, "--option", testcore.tone_key ++ "=off" });
    try in.expectCommand(&.{ "step", "1" }, 0, "frame 1");
    const go: Order = .{ .in = &in, .args = &.{"resume"} };
    var a: Attached = try .run(&in, &id, &.{ "--keyboard", "kitty" }, &.{.{ .bytes = "", .log = first_picture, .act = go.act() }});
    defer a.deinit();
    try a.expectEnd(0, ": finished @ ");
    const on = std.mem.count(u8, a.r.log_text, "info(play): audio: on, after ");
    const none = std.mem.count(u8, a.r.log_text, "(play): audio: none: ");
    if (on + none != 1) {
        a.r.dump();
        return error.TestUnexpectedResult;
    }
}

test "attach: another session from the session explorer; the first runs on, and so does the second after a detach" {
    if (is_windows) return error.SkipZigTest;
    var in: Instances = try .init();
    defer in.deinit();
    defer in.killAll();
    const first = try in.start(&.{ "--playable", "--speed", "1", "--rom", rom, "--name", "first" });
    try Instances.waitForNextSecond();
    const second = try in.start(&.{ "--playable", "--speed", "1", "--rom", rom, "--name", "second" });
    var a: Attached = try .run(&in, &first, quiet_kitty, &(sessionMenuThen(Keys.typed('s')) ++ [_]pty.Step{
        .{ .bytes = comptime Keys.typed('G') ++ Keys.typed('a'), .out = "second" },
        .{ .bytes = Keys.space, .log = first_picture },
        .{ .bytes = Keys.typed('q'), .out = menu_shown },
        .{ .bytes = Keys.typed('d'), .out = session_menu_shown },
    }));
    defer a.deinit();
    try a.expectEnd(0, "remoo: Detached from testcore (session second)");
    try pty.expectContains(a.r.log_text, "info(messages): Detached from testcore (session first)\n");
    try pty.expectContains(a.r.log_text, "info(messages): Attached to testcore (session second)\n");
    try expectRunsOn(&in, &first);
    try expectRunsOn(&in, &second);
}
