const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const time = @import("../time.zig");
const keys = @import("../term/keys.zig");
const text = @import("../term/text.zig");
const path = @import("../fs/path.zig");
const fs_reason = @import("../fs/reason.zig");
const LastRom = @import("../state/last_rom.zig").LastRom;
const Store = @import("../state/Store.zig");
const resolve = @import("../cores/resolve.zig");
const catalog = @import("../cores/catalog.zig");
const CoreContext = @import("../cores/Context.zig");
const commands = @import("../cores/commands.zig");
const common = @import("../ui/common.zig");
const Browser = @import("../browse/Browser.zig");
const View = @import("../browse/View.zig");
const Reader = @import("../browse/Reader.zig");
const Listing = @import("../browse/Listing.zig");
const Installer = @import("../browse/Installer.zig");

const log = std.log.scoped(.app);
const os = builtin.os.tag;
const is_windows = os == .windows;
const ns_per_ms = std.time.ns_per_ms;

const Roms = @This();

const startup_timeout_ns: i96 = 3 * std.time.ns_per_s;
const poll_ns: i96 = 100 * ns_per_ms;
const max_reason_lines = 4;

pub const Config = struct {
    env: *const std.process.Environ.Map,
    store: *const Store,
    browser: Browser.Config,
    core: []const u8,
    cores_path: ?[]const u8,
    buildbot_url: ?[]const u8,
    first: ?StartDir,
    cwd: []const u8,
};

pub const Launch = struct {
    rom: []u8,
    core: []u8,
    beside_others: bool = false,

    pub fn coreName(l: *const Launch) []const u8 {
        return catalog.coreOfPath(l.core);
    }

    pub fn free(l: Launch, gpa: Allocator) void {
        gpa.free(l.rom);
        gpa.free(l.core);
    }
};

pub const Did = struct {
    closed: bool = false,
    quit: bool = false,
    controls: bool = false,
    sessions: bool = false,
};

pub const StartDir = struct {
    path: []const u8,
    what: enum { last_rom, saved, roms_dir },

    fn label(s: StartDir) []const u8 {
        return switch (s.what) {
            .last_rom => "the last ROM's directory",
            .saved => "the saved directory",
            .roms_dir => "roms.dir",
        };
    }
};

pub const OpenLast = struct {
    dir: []const u8,
    rom: []const u8,
    core: []const u8,
    launch: bool,
    notice: []const u8 = "",
};

pub fn openLast(arena: Allocator, io: Io, saved: ?LastRom, core_flag: bool) Allocator.Error!?OpenLast {
    const lr = saved orelse {
        log.info("roms.open_last: no ROM played yet", .{});
        return null;
    };
    const dir = (path.parent(lr.path, os) orelse return null).dir;
    var l: OpenLast = .{ .dir = try arena.dupe(u8, dir), .rom = try arena.dupe(u8, lr.path), .core = try arena.dupe(u8, lr.core), .launch = false };
    const name = Io.Dir.path.basename(lr.path);
    if (try missing(arena, io, lr.path)) |why| {
        l.notice = try arena.print("Last ROM {s}: {s}", .{ why, name });
    } else if (if (core_flag or catalog.systemForRom(lr.path) != null) null else try missing(arena, io, lr.core)) |why| {
        l.notice = try arena.print("Last ROM's core {s}: {s}", .{ why, Io.Dir.path.basename(lr.core) });
    } else l.launch = true;
    return l;
}

fn missing(arena: Allocator, io: Io, p: []const u8) Allocator.Error!?[]const u8 {
    const st = Io.Dir.cwd().statFile(io, p, .{}) catch |err| return switch (err) {
        error.FileNotFound => "missing",
        else => try arena.print("unreadable ({s})", .{fs_reason.of(err)}),
    };
    return if (st.kind == .directory) "is a directory" else null;
}

pub fn joinNotices(arena: Allocator, a: []const u8, b: []const u8) Allocator.Error![]const u8 {
    if (a.len == 0) return b;
    if (b.len == 0) return a;
    return std.mem.concat(arena, u8, &.{ b, "; ", a });
}

const PendingLaunch = struct {
    rom: []u8,
    core: catalog.CoreName,
    system: ?catalog.System,
    installing: bool = false,
};

gpa: Allocator,
io: Io,
cfg: Config,
is_open: bool = false,
dirty: bool = false,
reader: Reader,
browser: Browser,
view: View = undefined,
fx: Browser.Effects = .{},
installer: ?Installer = null,
pending_launch: ?PendingLaunch = null,
ready: ?Launch = null,
asked: ?Launch = null,
to_attach: ?Launch = null,
left: ?[]u8 = null,
startup: Startup = .{ .stage = .done, .deadline = 0 },
read_since: i96 = 0,
startup_err: anyerror = error.Unexpected,

pub fn init(gpa: Allocator, io: Io, cfg: Config) Roms {
    return .{
        .gpa = gpa,
        .io = io,
        .cfg = cfg,
        .reader = .init(io, std.heap.smp_allocator),
        .browser = .init(gpa, cfg.browser),
    };
}

pub fn deinit(r: *Roms) void {
    r.stopInstalling();
    r.dropPendingLaunch();
    for ([_]?Launch{ r.ready, r.asked, r.to_attach }) |launch_or_none| if (launch_or_none) |l| l.free(r.gpa);
    if (r.left) |p| r.gpa.free(p);
    r.browser.deinit();
    r.reader.deinit();
    r.* = undefined;
}

pub fn stopInstalling(r: *Roms) void {
    const inst = if (r.installer) |*i| i else return;
    if (inst.job != null) log.info("quitting: cancelling the install", .{});
    inst.cancel();
    inst.join();
}

pub fn show(r: *Roms, now: i96) Allocator.Error!void {
    r.is_open = true;
    r.dirty = true;
    if (r.browser.pending != null) {
        r.reader.abandon();
        r.browser.dropRead(&r.fx);
    }
    if (r.browser.loaded) |l| {
        return r.showRom(l.path, now);
    }
    if (r.left) |rom| {
        r.left = null;
        defer r.gpa.free(rom);
        return r.showRom(rom, now);
    }
    if (r.browser.dir != null) return r.browser.reread(now, &r.fx);
    r.startup = .init(r.cfg.first != null, now);
    const dir = if (r.cfg.first) |f| f.path else r.cfg.cwd;
    if (r.cfg.first) |f| {
        log.info("starting in {s} {f}", .{ f.label(), text.escaped(dir) });
    } else log.info("no saved directory or roms.dir: starting in the working directory {f}", .{text.escaped(dir)});
    try r.browser.open(dir, .first, now, &r.fx);
}

fn showRom(r: *Roms, rom: []const u8, now: i96) Allocator.Error!void {
    const p = path.parent(rom, os) orelse return;
    const name = try r.gpa.dupe(u8, p.child_name);
    errdefer r.gpa.free(name);
    try r.browser.open(p.dir, .{ .name = name }, now, &r.fx);
}

pub fn close(r: *Roms) void {
    r.is_open = false;
}

pub fn handle(r: *Roms, in: keys.Input, now: i96) Allocator.Error!Did {
    try r.browser.handle(in, now, &r.fx);
    return r.applyEffects(now);
}

pub fn tick(r: *Roms, now: i96) Allocator.Error!Did {
    try r.pollReader(now);
    if (r.startup.active()) _ = try r.startupEvent(.tick, now);
    if (r.installing()) try r.pollInstaller();
    if (r.is_open) r.browser.tick(now, &r.fx);
    return r.applyEffects(now);
}

pub fn nextDeadline(r: *const Roms, now: i96) ?i96 {
    var at: ?i96 = if (r.is_open) r.browser.nextDeadline() else null;
    if (r.reader.current != null or r.installing()) at = time.earliest(at, now + poll_ns);
    if (r.startup.active()) at = time.earliest(at, r.startup.deadline);
    return at;
}

pub fn takeLaunch(r: *Roms) ?Launch {
    defer r.ready = null;
    return r.ready;
}

pub fn takeAttach(r: *Roms) ?Launch {
    defer r.to_attach = null;
    return r.to_attach;
}

pub fn askRunning(r: *Roms, l: Launch, sessions: usize, now: i96) Allocator.Error!void {
    if (r.asked) |old| old.free(r.gpa);
    r.asked = l;
    try r.reveal(l.rom, now);
    try r.browser.askRunning(Io.Dir.path.stem(l.rom), sessions, &r.fx);
}

fn answered(r: *Roms, answer: common.Running) void {
    var l = r.asked orelse return;
    r.asked = null;
    switch (answer) {
        .attach => {
            std.debug.assert(r.to_attach == null);
            r.to_attach = l;
        },
        .another => {
            std.debug.assert(r.ready == null);
            l.beside_others = true;
            r.ready = l;
        },
        .cancel => l.free(r.gpa),
    }
}

fn reveal(r: *Roms, rom: []const u8, now: i96) Allocator.Error!void {
    if (r.is_open) return;
    r.is_open = true;
    try r.showRom(rom, now);
}

pub fn launchAtStart(r: *Roms, last: OpenLast, now: i96) Allocator.Error!void {
    log.info("roms.open_last: launching {f}", .{text.escaped(last.rom)});
    if (r.cfg.core.len > 0 or catalog.systemForRom(last.rom) != null) {
        try r.launch(last.rom);
        if (r.ready != null) return;
        r.is_open = true;
        return r.showRom(last.rom, now);
    }
    const rom = try r.gpa.dupe(u8, last.rom);
    errdefer r.gpa.free(rom);
    r.setReady(rom, try r.gpa.dupe(u8, last.core));
}

pub fn launched(r: *Roms, rom: []const u8) Allocator.Error!void {
    try r.browser.setLoaded(rom, Io.Dir.path.stem(rom));
    r.close();
}

pub fn unloaded(r: *Roms) Allocator.Error!void {
    const l = r.browser.loaded orelse return;
    if (!r.is_open) {
        const rom = try r.gpa.dupe(u8, l.path);
        if (r.left) |old| r.gpa.free(old);
        r.left = rom;
    }
    r.browser.clearLoaded();
    r.dirty = true;
}

pub fn launchFailed(r: *Roms, l: *const Launch, why: []const u8, now: i96) Allocator.Error!void {
    try r.reveal(l.rom, now);
    try r.showFailureIn(l.rom, l.coreName(), why);
}

fn showFailure(r: *Roms, rom: []const u8, why: []const u8) Allocator.Error!void {
    return r.showFailureIn(rom, null, why);
}

fn showFailureIn(r: *Roms, rom: []const u8, core: ?[]const u8, why: []const u8) Allocator.Error!void {
    log.err("cannot launch {f} with {f}: {f}", .{ text.escaped(rom), text.escaped(core orelse "no core"), text.escaped(why) });
    var first: text.Message(256) = .{};
    first.set("Launch failed: {s}", .{Io.Dir.path.stem(rom)});
    var which: text.Message(256) = .{};
    var lines: [max_reason_lines + 2][]const u8 = undefined;
    lines[0] = first.message();
    var n: usize = 1;
    if (core) |c| {
        which.set("Core: {s}", .{c});
        lines[1] = which.message();
        n = 2;
    }
    const told = n;
    var it = std.mem.tokenizeScalar(u8, why, '\n');
    while (it.next()) |line| : (n += 1) {
        if (n == told + max_reason_lines) break;
        lines[n] = if (std.mem.startsWith(u8, line, "remoo: ")) line["remoo: ".len..] else line;
    }
    const reason = if (n > told) lines[told] else "no reason given";
    if (core) |c|
        try r.browser.tell(.err, "{s} ({s}: {s})", .{ lines[0], c, reason })
    else
        try r.browser.tell(.err, "{s} ({s})", .{ lines[0], reason });
    try r.browser.showError(lines[0..n], &r.fx);
}

fn setReady(r: *Roms, rom: []u8, core: []u8) void {
    std.debug.assert(r.ready == null);
    r.ready = .{ .rom = rom, .core = core };
}

fn installing(r: *const Roms) bool {
    return if (r.installer) |i| i.job != null else false;
}

fn applyEffects(r: *Roms, t: i96) Allocator.Error!Did {
    var did: Did = .{};
    while (r.fx.len > 0) {
        const batch = r.fx;
        r.fx.clear();
        const s = batch.slice();
        for (s, 0..) |e, i| switch (e) {
            .redraw => r.dirty = true,
            .read_dir => |p| try r.startRead(p, .{}, t),
            .complete => |p| try r.startRead(p, .{ .include_hidden = true }, t),
            .abandon_read => {
                r.reader.abandon();
                if (r.startup.active()) {
                    const replaced = for (s[i + 1 ..]) |later| {
                        if (later == .read_dir or later == .complete) break true;
                    } else false;
                    _ = try r.startupEvent(if (replaced) .took_over else .abandoned, t);
                }
            },
            .launch => |p| try r.launch(p),
            .close => {
                r.close();
                did.closed = true;
            },
            .open_controls => did.controls = true,
            .open_sessions => did.sessions = true,
            .install => try r.startInstall(),
            .install_declined => if (r.pending_launch) |pl| {
                log.info("launch of {f} dropped: {s} not installed", .{ text.escaped(pl.rom), pl.core.slice() });
                r.dropPendingLaunch();
            },
            .cancel_install => try r.cancelInstall(),
            .running => |answer| r.answered(answer),
            .quit => did.quit = true,
        };
    }
    return did;
}

fn launch(r: *Roms, rom_in: []const u8) Allocator.Error!void {
    const rom = try r.gpa.dupe(u8, rom_in);
    var owned = true;
    defer if (owned) r.gpa.free(rom);

    var why: resolve.Reason = .{};
    const outcome = r.resolveCore(rom, &why) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Reported => return r.showFailure(rom, why.message()),
        else => {
            log.err("checking the installed cores for {f}: {t}", .{ text.escaped(rom), e });
            return r.showFailure(rom, @errorName(e));
        },
    };
    switch (outcome) {
        .path => |core| {
            owned = false;
            r.setReady(rom, core);
        },
        .not_installed => |ni| {
            const platform: catalog.Platform = .native();
            if (platform.buildbotDir() == null) return r.showFailure(rom, commands.windows_aarch64_msg);
            log.info("{f}: {s} isn't installed; asking to install it", .{ text.escaped(rom), ni.core.slice() });
            owned = false;
            r.dropPendingLaunch();
            r.pending_launch = .{ .rom = rom, .core = ni.core, .system = ni.system };
            try r.browser.askInstall(ni.core.slice(), if (ni.chosenFor()) |c| c.label() else null, !platform.signed(), &r.fx);
        },
    }
}

fn resolveCore(r: *Roms, rom: []const u8, why: *resolve.Reason) !resolve.Outcome {
    const cores = try resolve.openCoresFor(r.io, r.cfg.cores_path, r.cfg.core, why);
    defer resolve.closeCores(cores);
    return resolve.resolveOutcome(r.gpa, cores, r.cfg.core, rom, r.cfg.store.activeCores(), why);
}

fn dropPendingLaunch(r: *Roms) void {
    const pl = r.pending_launch orelse return;
    r.gpa.free(pl.rom);
    r.pending_launch = null;
}

fn startInstall(r: *Roms) Allocator.Error!void {
    const pl = r.pending_launch orelse return;
    var why: text.Message(256) = .{};
    const inst = r.getInstaller(&why) orelse {
        defer r.dropPendingLaunch();
        return r.showFailure(pl.rom, why.message());
    };
    const started = inst.start(pl.core.slice(), pl.system) catch |e| {
        if (e == error.OutOfMemory) return error.OutOfMemory;
        log.err("cannot start the install of {s}: {t}", .{ pl.core.slice(), e });
        defer r.dropPendingLaunch();
        return r.showFailure(pl.rom, @errorName(e));
    };
    switch (started) {
        .started => {
            r.pending_launch.?.installing = true;
            try r.browser.installStarted(pl.core.slice(), &r.fx);
        },
        .refused => |msg| {
            defer r.dropPendingLaunch();
            try r.showFailure(pl.rom, msg);
        },
        .busy => {
            log.info("install of {s} not started: a cancelled one is still ending", .{pl.core.slice()});
            r.dropPendingLaunch();
            try r.browser.tell(.warning, "A cancelled install is still ending", .{});
            r.dirty = true;
        },
    }
}

fn getInstaller(r: *Roms, why: *text.Message(256)) ?*Installer {
    if (r.installer) |*i| return i;
    const cores_path = r.cfg.cores_path orelse {
        why.set("no cores directory (home directory not set)", .{});
        return null;
    };
    const source = CoreContext.Source.fromProcess(r.cfg.env, r.cfg.buildbot_url) catch {
        why.set("{f}", .{CoreContext.badBaseUrl(r.cfg.env.get(CoreContext.base_url_env).?)});
        return null;
    };
    r.installer = .init(.{ .io = r.io, .gpa = r.gpa, .cores_path = cores_path, .source = source });
    return &r.installer.?;
}

fn cancelInstall(r: *Roms) Allocator.Error!void {
    if (r.installer) |*inst| inst.cancel();
    const pl = r.pending_launch orelse return;
    log.info("install of {s} cancelled; {f} not launched", .{ pl.core.slice(), text.escaped(pl.rom) });
    r.dropPendingLaunch();
    try r.browser.tell(.news, "Install cancelled", .{});
    r.dirty = true;
}

fn installingLaunch(r: *Roms) ?PendingLaunch {
    const pl = r.pending_launch orelse return null;
    return if (pl.installing) pl else null;
}

fn pollInstaller(r: *Roms) Allocator.Error!void {
    const inst = &(r.installer orelse return);
    switch (inst.poll()) {
        .idle => {},
        .running => |got| if (r.installingLaunch() != null) try r.browser.installProgress(got.received, got.total, &r.fx),
        .done => {
            const pl = r.installingLaunch() orelse return log.info("a cancelled install ended", .{});
            r.browser.installEnded(&r.fx);
            r.pending_launch = null;
            log.info("installed {s}; launching {f}", .{ pl.core.slice(), text.escaped(pl.rom) });
            var why: resolve.Reason = .{};
            const outcome = r.resolveCore(pl.rom, &why) catch |e| {
                defer r.gpa.free(pl.rom);
                if (e == error.OutOfMemory) return error.OutOfMemory;
                return r.showFailure(pl.rom, if (e == error.Reported) why.message() else @errorName(e));
            };
            switch (outcome) {
                .path => |core| r.setReady(pl.rom, core),
                .not_installed => {
                    defer r.gpa.free(pl.rom);
                    try r.showFailure(pl.rom, "the core was installed but can't be found");
                },
            }
        },
        .failed => |msg| {
            const pl = r.installingLaunch() orelse return log.info("a cancelled install ended", .{});
            r.browser.installEnded(&r.fx);
            defer r.dropPendingLaunch();
            log.err("install of {s} failed: {s}", .{ pl.core.slice(), msg });
            try r.showFailureIn(pl.rom, pl.core.slice(), msg);
        },
        .canceled => log.info("a cancelled install ended", .{}),
    }
}

fn startRead(r: *Roms, p: []const u8, opts: Listing.Options, t: i96) Allocator.Error!void {
    const started = r.reader.start(p, opts) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => {
            log.err("cannot start a reader thread for {f}: {t}", .{ text.escaped(p), err });
            return r.browser.readFailed(err, &r.fx);
        },
    };
    switch (started) {
        .started => r.read_since = t,
        .readopted => log.info("waiting for the earlier read of {f}", .{text.escaped(p)}),
        .busy => try r.browser.readBusy(&r.fx),
    }
}

fn pollReader(r: *Roms, t: i96) Allocator.Error!void {
    switch (r.reader.poll()) {
        .idle => {},
        .reading => |entries| r.browser.readProgress(entries, t, &r.fx),
        .done => |listing| {
            const dir = r.browser.pending.?.path;
            log.info("read {f}: {d} entries{s} in {d} ms", .{
                text.escaped(dir),                             listing.entries.len,
                if (listing.truncated) " (truncated)" else "", @divTrunc(t - r.read_since, ns_per_ms),
            });
            if (r.startup.active()) _ = try r.startupEvent(.done, t);
            try r.browser.listingReady(listing, &r.fx);
        },
        .failed => |err| {
            if (r.startup.active()) {
                r.startup_err = err;
                if (!try r.startupEvent(.failed, t)) return;
            }
            try r.browser.readFailed(err, &r.fx);
        },
    }
}

fn startupEvent(r: *Roms, ev: Startup.Event, t: i96) Allocator.Error!bool {
    switch (r.startup.step(ev, t)) {
        .accept => return true,
        .wait, .stop => {},
        .fallback => |why| {
            const f = r.cfg.first.?;
            const dir = f.path;
            const what: []const u8 = if (f.what == .roms_dir) "roms.dir " else "";
            switch (why) {
                .slow => {
                    r.reader.abandon();
                    r.browser.dropRead(&r.fx);
                    try r.browser.tell(.warning, "Unresponsive: {s}{s}", .{ what, dir });
                },
                .failed => {
                    r.browser.dropRead(&r.fx);
                    const reason = Listing.reason(r.startup_err);
                    try r.browser.tell(.warning, "Unreadable: {s}{s} ({s})", .{ what, dir, reason });
                },
                .abandoned => {
                    try r.browser.tell(.warning, "Stopped reading {s}{s}", .{ what, dir });
                },
            }
            try r.browser.open(r.cfg.cwd, .first, t, &r.fx);
        },
        .give_up => {
            log.warn("the working directory {f} didn't answer within 3 s", .{text.escaped(r.cfg.cwd)});
            r.reader.abandon();
            try r.browser.readFailed(error.Timeout, &r.fx);
        },
    }
    return false;
}

const Startup = struct {
    stage: Stage,
    deadline: i96,

    pub const Stage = enum { first, cwd, done };

    pub const Event = enum {
        done,
        failed,
        abandoned,
        took_over,
        tick,
    };

    pub const Why = enum { failed, slow, abandoned };

    pub const Action = union(enum) {
        wait,
        accept,
        stop,
        fallback: Why,
        give_up,
    };

    pub fn init(has_first: bool, now: i96) Startup {
        return .{ .stage = if (has_first) .first else .cwd, .deadline = now + startup_timeout_ns };
    }

    pub fn active(s: *const Startup) bool {
        return s.stage != .done;
    }

    pub fn step(s: *Startup, ev: Event, now: i96) Action {
        const stage = s.stage;
        if (stage == .done) return .wait;
        switch (ev) {
            .tick => if (now < s.deadline) return .wait,
            .done => {
                s.stage = .done;
                return .accept;
            },
            .took_over => {
                s.stage = .done;
                return .stop;
            },
            .failed, .abandoned => {},
        }
        if (stage == .first) {
            s.stage = .cwd;
            s.deadline = now + startup_timeout_ns;
            return .{ .fallback = switch (ev) {
                .tick => .slow,
                .failed => .failed,
                .abandoned => .abandoned,
                .done, .took_over => unreachable,
            } };
        }
        s.stage = .done;
        return switch (ev) {
            .tick => .give_up,
            .failed => .accept,
            .abandoned => .stop,
            .done, .took_over => unreachable,
        };
    }
};

const testing = std.testing;
const logs = @import("../testing/logs.zig");
const s_ns = std.time.ns_per_s;

test "startup: the saved directory read in time is used" {
    var s: Startup = .init(true, 0);
    try testing.expectEqual(Startup.Action.wait, s.step(.tick, 2 * s_ns));
    try testing.expectEqual(Startup.Action.accept, s.step(.done, 2 * s_ns));
    try testing.expect(!s.active());
}

test "startup: a missing saved directory falls back to the working directory" {
    var s: Startup = .init(true, 0);
    try testing.expectEqual(Startup.Action{ .fallback = .failed }, s.step(.failed, s_ns));
    try testing.expectEqual(Startup.Stage.cwd, s.stage);
    try testing.expectEqual(Startup.Action.wait, s.step(.tick, 3 * s_ns));
    try testing.expectEqual(Startup.Action.accept, s.step(.done, 3 * s_ns));
    try testing.expect(!s.active());
}

test "startup: a slow saved directory is dropped after 3 s, then the working directory read" {
    var s: Startup = .init(true, 0);
    try testing.expectEqual(Startup.Action.wait, s.step(.tick, startup_timeout_ns - 1));
    try testing.expectEqual(Startup.Action{ .fallback = .slow }, s.step(.tick, startup_timeout_ns));
    try testing.expectEqual(2 * startup_timeout_ns, s.deadline);
    try testing.expectEqual(Startup.Action.accept, s.step(.done, startup_timeout_ns + s_ns));
}

test "startup: the working directory failing too shows it can't be read" {
    var s: Startup = .init(true, 0);
    _ = s.step(.failed, 0);
    try testing.expectEqual(Startup.Action.accept, s.step(.failed, s_ns));
    try testing.expect(!s.active());
    s = .init(false, 0);
    try testing.expectEqual(Startup.Stage.cwd, s.stage);
    try testing.expectEqual(Startup.Action.wait, s.step(.tick, startup_timeout_ns - 1));
    try testing.expectEqual(Startup.Action.give_up, s.step(.tick, startup_timeout_ns));
    try testing.expect(!s.active());
    try testing.expectEqual(Startup.Action.wait, s.step(.tick, 10 * startup_timeout_ns));
}

test "startup: Esc falls back from the saved directory; the path prompt takes over" {
    var s: Startup = .init(true, 0);
    try testing.expectEqual(Startup.Action{ .fallback = .abandoned }, s.step(.abandoned, s_ns));
    try testing.expectEqual(Startup.Action.stop, s.step(.abandoned, s_ns));
    s = .init(true, 0);
    try testing.expectEqual(Startup.Action.stop, s.step(.took_over, s_ns));
    try testing.expectEqual(Startup.Action.wait, s.step(.tick, 10 * startup_timeout_ns));
}

test "openLast: nothing played; the ROM missing; its core missing, which counts only when the extension names no console and there is no --core" {
    if (is_windows) return error.SkipZigTest;
    const lv = logs.quiet();
    defer logs.restore(lv);
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "game.bin", .data = "rom" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "game.sfc", .data = "rom" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "core.so", .data = "core" });
    const root = try tmp.dir.realPathFileAlloc(testing.io, ".", arena);
    const rom = try Io.Dir.path.join(arena, &.{ root, "game.bin" });
    const snes = try Io.Dir.path.join(arena, &.{ root, "game.sfc" });
    const core = try Io.Dir.path.join(arena, &.{ root, "core.so" });
    const gone = try Io.Dir.path.join(arena, &.{ root, "gone.sfc" });

    try testing.expectEqual(null, try openLast(arena, testing.io, null, false));

    const ok = (try openLast(arena, testing.io, .{ .path = rom, .core = core }, false)).?;
    try testing.expect(ok.launch);
    try testing.expectEqualStrings(root, ok.dir);
    try testing.expectEqualStrings("", ok.notice);

    const no_rom = (try openLast(arena, testing.io, .{ .path = gone, .core = core }, false)).?;
    try testing.expect(!no_rom.launch);
    try testing.expectEqualStrings(root, no_rom.dir);
    try testing.expectEqualStrings("Last ROM missing: gone.sfc", no_rom.notice);

    const no_core = (try openLast(arena, testing.io, .{ .path = rom, .core = gone }, false)).?;
    try testing.expect(!no_core.launch);
    try testing.expectEqualStrings("Last ROM's core missing: gone.sfc", no_core.notice);
    try testing.expect((try openLast(arena, testing.io, .{ .path = rom, .core = gone }, true)).?.launch);
    try testing.expect((try openLast(arena, testing.io, .{ .path = snes, .core = gone }, false)).?.launch);

    const dir = (try openLast(arena, testing.io, .{ .path = root, .core = core }, false)).?;
    try testing.expect(!dir.launch);
    try testing.expect(std.mem.startsWith(u8, dir.notice, "Last ROM is a directory: "));
}

test "joinNotices: the open-last notice first" {
    var arena_state: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena_state.deinit();
    const a = arena_state.allocator();
    try testing.expectEqualStrings("x", try joinNotices(a, "", "x"));
    try testing.expectEqualStrings("y", try joinNotices(a, "y", ""));
    try testing.expectEqualStrings("x; y", try joinNotices(a, "y", "x"));
}
