const std = @import("std");
const Pinned = @import("../Pinned.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const keys = @import("../term/keys.zig");
const caps = @import("../term/caps.zig");
const panel = @import("../ui/panel.zig");
const map = @import("map.zig");
const Store = @import("Store.zig");
const Screen = @import("Screen.zig");
const View = @import("View.zig");
const Input = @import("../gamepad/input.zig").Input;
const Ports = @import("../gamepad/Ports.zig");

const log = std.log.scoped(.controls);

const Host = @This();

pub const Origin = enum { game_mode, tui_mode, browser };

pub const Over = struct {
    running: bool = false,
    name: []const u8,
    system: map.System,
};

pub const Outcome = struct {
    redraw: bool = false,
    closed: ?Origin = null,
    handoff: ?keys.Event = null,
};

pinned: Pinned = .{},
gpa: Allocator,
io: Io,
store: Store,
screen: Screen,
view: View,
fx: Screen.Effects = .{},
origin: Origin = .browser,
was_running: bool = false,
backdrop_stale: bool = true,
save_error: ?anyerror = null,
out: Io.Writer.Allocating,

pub fn init(h: *Host, gpa: Allocator, io: Io, store: Store, screen_cfg: Screen.Config, frame: panel.Frame) void {
    h.* = .{
        .gpa = gpa,
        .io = io,
        .store = store,
        .screen = undefined,
        .view = .init(frame),
        .out = .init(gpa),
    };
    h.screen = .init(screen_cfg, &h.store);
    h.screen.label_style = if (frame.icons == .ascii) .words else .symbols;
    h.pinned.pin();
}

pub fn deinit(h: *Host) void {
    h.out.deinit();
}

pub fn isOpen(h: *const Host) bool {
    return h.screen.is_open;
}

pub fn mapping(h: *const Host, sys: map.System) *const map.Mapping {
    h.pinned.assertNotMoved();
    return h.store.mapping(sys);
}

pub fn global(h: *const Host) *const map.Global {
    h.pinned.assertNotMoved();
    return &h.store.global.mapping;
}

pub fn mappings(h: *const Host) map.Mappings {
    return h.store.mappings();
}

pub fn open(h: *Host, origin: Origin, over: ?Over) Outcome {
    h.pinned.assertNotMoved();
    h.origin = origin;
    h.was_running = if (over) |o| o.running else false;
    h.view.game = if (over) |o| o.name else "";
    log.info("controls opened from {t}{s}", .{ origin, if (h.was_running) ": game paused" else "" });
    h.backdrop_stale = true;
    h.fx.clear();
    const at: ?map.System = if (origin == .browser) null else if (over) |o| o.system else null;
    h.screen.open(at, &h.fx);
    return h.apply();
}

pub fn handle(h: *Host, in: keys.Input) Outcome {
    h.pinned.assertNotMoved();
    std.debug.assert(h.isOpen());
    h.fx.clear();
    h.screen.handle(in, &h.fx);
    return h.apply();
}

pub fn padPressed(h: *Host, port: ?u8, i: Input) Outcome {
    h.pinned.assertNotMoved();
    h.fx.clear();
    h.screen.padPressed(port, i, &h.fx);
    return h.apply();
}

pub fn padReleased(h: *Host, port: ?u8, i: Input) void {
    h.screen.padReleased(port, i);
}

pub fn padGone(h: *Host, port: ?u8) void {
    h.screen.padGone(port);
}

pub fn setGamepad(h: *Host, port: u8, identity: ?Ports.Identity) void {
    h.screen.setGamepad(port, identity);
}

pub fn resize(h: *Host, cols: u32, rows: u32) void {
    h.view.frame.resize(cols, rows);
    h.backdrop_stale = true;
}

pub fn gameGone(h: *Host) void {
    h.was_running = false;
    h.view.game = "";
    h.origin = .browser;
    h.backdrop_stale = true;
}

pub fn draw(h: *Host, behind: ?panel.Behind, ws: ?caps.WinSize) ![]const u8 {
    h.pinned.assertNotMoved();
    try h.view.frame.place(behind, ws, &h.backdrop_stale);
    h.out.clearRetainingCapacity();
    try h.view.draw(&h.out.writer, &h.screen);
    return h.out.written();
}

fn apply(h: *Host) Outcome {
    var out: Outcome = .{};
    var i: usize = 0;
    while (i < h.fx.len) : (i += 1) switch (h.fx.buf[i]) {
        .redraw => out.redraw = true,
        .changed => |sec| {
            out.redraw = true;
            h.save(sec);
        },
        .closed => out.closed = h.close(),
        .handoff => |e| out.handoff = e,
    };
    return out;
}

fn save(h: *Host, sec: map.Section) void {
    log.info("controls.{t} changed", .{sec});
    h.store.save(h.io, h.gpa) catch |err| {
        h.save_error = err;
        h.screen.showError(&.{"controls.lua not saved"}, &h.fx);
    };
}

pub fn takeSaveError(h: *Host) ?anyerror {
    defer h.save_error = null;
    return h.save_error;
}

fn close(h: *Host) Origin {
    log.info("controls closed: back to {t}{s}", .{ h.origin, if (h.was_running) ", game running" else "" });
    h.was_running = false;
    return h.origin;
}

const testing = std.testing;
const logs = @import("../testing/logs.zig");
const ConfigFile = @import("../config/Config.zig");

const Fixture = struct {
    tmp: testing.TmpDir,
    path: []u8,
    cfg: ConfigFile = .{},
    h: Host = undefined,

    fn create() !*Fixture {
        const f = try testing.allocator.create(Fixture);
        errdefer testing.allocator.destroy(f);
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        const dir = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
        defer testing.allocator.free(dir);
        f.* = .{ .tmp = tmp, .path = try Io.Dir.path.join(testing.allocator, &.{ dir, "controls.lua" }) };
        var store: Store = .init(&f.cfg, f.path);
        store.required = true;
        f.h.init(testing.allocator, testing.io, store, .{}, .{ .cols = 80, .rows = 24 });
        return f;
    }

    fn destroy(f: *Fixture) void {
        f.h.deinit();
        testing.allocator.free(f.path);
        f.tmp.cleanup();
        testing.allocator.destroy(f);
    }

    fn key(f: *Fixture, e: keys.Event) Outcome {
        return f.h.handle(.{ .key = e });
    }

    fn char(f: *Fixture, c: u21) Outcome {
        return f.key(keys.Event.char(c));
    }

    fn named(f: *Fixture, n: keys.Named) Outcome {
        return f.key(keys.Event.named(n));
    }

    fn selectRow(f: *Fixture, b: map.Button) void {
        f.h.screen.row = @intCast(std.mem.findScalar(map.Button, f.h.screen.section.system().?.buttons(), b).?);
    }
};

const over_game: Over = .{ .running = true, .name = "test", .system = .retropad };

test "a rebind changes the mapping at once, and is saved" {
    var f = try Fixture.create();
    defer f.destroy();
    _ = f.h.open(.game_mode, over_game);
    try testing.expect(f.h.isOpen() and f.h.was_running);
    try testing.expectEqual(Screen.Layer.view, f.h.screen.layer);
    try testing.expectEqual(map.Section.retropad, f.h.screen.section);

    f.selectRow(.a);
    _ = f.named(.enter);
    const o = f.char('m');
    try testing.expect(o.redraw and o.closed == null);
    try testing.expect(f.h.mapping(.retropad).get(.{ .port = 0, .button = .a }).?.eql(.{ .char = 'm' }));
    const saved = try f.tmp.dir.readFileAlloc(testing.io, "controls.lua", testing.allocator, .limited(1 << 16));
    defer testing.allocator.free(saved);
    try testing.expect(std.mem.find(u8, saved, "a = \"m\"") != null);

    try testing.expectEqual(Origin.game_mode, f.char(' ').closed.?);
    try testing.expect(!f.h.isOpen());
}

test "controls that can't be saved show a box, and the error is given once" {
    const lv = logs.quiet();
    defer logs.restore(lv);
    var f = try Fixture.create();
    defer f.destroy();
    try f.tmp.dir.createDir(testing.io, "controls.lua", .default_dir);
    try f.tmp.dir.writeFile(testing.io, .{ .sub_path = "controls.lua/file", .data = "" });
    _ = f.h.open(.game_mode, over_game);
    f.selectRow(.a);
    _ = f.named(.enter);
    _ = f.char('m');
    try testing.expect(f.h.screen.overlay.? == .err);
    try testing.expect(f.h.takeSaveError() != null);
    try testing.expectEqual(null, f.h.takeSaveError());
}

test "over a game it opens at its system, and from the browser at the list; closing says where it came from" {
    var f = try Fixture.create();
    defer f.destroy();
    _ = f.h.open(.tui_mode, over_game);
    try testing.expectEqual(Screen.Layer.view, f.h.screen.layer);
    try testing.expectEqual(null, f.named(.escape).closed);
    try testing.expectEqual(Origin.tui_mode, f.named(.escape).closed.?);

    for ([_]?Over{ over_game, null }) |over| {
        _ = f.h.open(.browser, over);
        try testing.expectEqual(Screen.Layer.list, f.h.screen.layer);
        try testing.expectEqual(Origin.browser, f.char(' ').closed.?);
    }
}

test "Ctrl-C closes and is handed on" {
    var f = try Fixture.create();
    defer f.destroy();
    _ = f.h.open(.game_mode, over_game);
    const o = f.key(.{ .key = .{ .char = 'c' }, .mods = .{ .ctrl = true } });
    try testing.expectEqual(Origin.game_mode, o.closed.?);
    try testing.expect(o.handoff.?.isCtrlC());
}

test "a game that is gone under the screen: closing goes back to the browser" {
    var f = try Fixture.create();
    defer f.destroy();
    _ = f.h.open(.game_mode, over_game);
    f.h.gameGone();
    try testing.expect(!f.h.was_running);
    try testing.expectEqualStrings("", f.h.view.game);
    try testing.expectEqual(null, f.named(.escape).closed);
    try testing.expectEqual(Origin.browser, f.named(.escape).closed.?);
}

test "a failed save keeps the change and shows a box" {
    var f = try Fixture.create();
    defer f.destroy();
    try f.tmp.dir.writeFile(testing.io, .{ .sub_path = "file", .data = "" });
    const dir = Io.Dir.path.dirname(f.path).?;
    const bad = try Io.Dir.path.join(testing.allocator, &.{ dir, "file", "controls.lua" });
    defer testing.allocator.free(bad);
    f.h.store.path = bad;
    const lv = logs.quiet();
    defer logs.restore(lv);

    _ = f.h.open(.browser, null);
    _ = f.named(.enter);
    f.selectRow(.a);
    _ = f.named(.enter);
    try testing.expect(f.char('m').redraw);
    try testing.expect(f.h.mapping(.snes).get(.{ .port = 0, .button = .a }).?.eql(.{ .char = 'm' }));
    try testing.expect(f.h.screen.overlay.? == .err);
    const lines = f.h.screen.errLines();
    try testing.expectEqualStrings("controls.lua not saved", lines[0]);
    _ = f.char('x');
    try testing.expect(f.h.screen.overlay == null and f.h.isOpen());
}

test "a gamepad button bound here is saved, and Global applies at once" {
    var f = try Fixture.create();
    defer f.destroy();
    _ = f.h.open(.game_mode, over_game);
    f.selectRow(.a);
    try testing.expect(!f.h.padPressed(0, .r3).redraw);
    _ = f.named(.enter);
    try testing.expect(f.h.padPressed(0, .r3).redraw);
    try testing.expectEqual(.r3, f.h.mapping(.retropad).getPad(.{ .port = 0, .button = .a }));
    f.h.screen.section = .global;
    f.h.screen.row = 0;
    _ = f.named(.enter);
    _ = f.h.padPressed(0, .l3);
    try testing.expectEqual(.l3, f.h.global().pad.get(.mode));
    const saved = try f.tmp.dir.readFileAlloc(testing.io, "controls.lua", testing.allocator, .limited(1 << 16));
    defer testing.allocator.free(saved);
    try testing.expect(std.mem.find(u8, saved, "a = \"r3\"") != null);
    try testing.expect(std.mem.find(u8, saved, "mode = \"l3\"") != null);
}
